//! 射频状态与蓝牙错误码的映射、启动恢复与扫描重启的退避策略（#552）。纯状态逻辑，三平台可测。
//!
//! 两条原则：
//! - **fail-closed**：只有明确读到射频「开」才报 `PoweredOn`；读不到、读失败一律 `PoweredOff`。
//!   适配器不支持低能耗蓝牙才是 `Unsupported`；权限 / 策略 / 未授权是 `Unauthorized`。
//! - **有界恢复**：启动时拿不到确定的射频状态，就在后台按退避重探，探满次数即停（之后靠
//!   `Radio.StateChanged` 或重建后端）；扫描被系统异常停掉而射频仍开着，就按退避自动重启
//!   watcher，重启满次数即停并写日志。任何一条路径都不会无限重试。

use crate::{BleAdapterState, BlePlatformEvent, BleScanStopReason};
use std::time::{Duration, Instant};

use super::backend::{emit, BackendCore, Role, Transport};
use super::ServiceId;

/// WinRT `RadioState` 的中性表示。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RadioKind {
    On,
    Off,
    Disabled,
    Unknown,
}

/// 平台报上来的蓝牙错误类别（与 WinRT `BluetoothError` 以及 `E_ACCESSDENIED` 一一对应）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum BtErrorKind {
    Success,
    RadioNotAvailable,
    ResourceInUse,
    DeviceNotConnected,
    OtherError,
    DisabledByPolicy,
    NotSupported,
    DisabledByUser,
    ConsentRequired,
    TransportNotSupported,
    /// HRESULT `E_ACCESSDENIED`：系统拒绝了这次访问（没有权限）。
    AccessDenied,
    Unknown,
}

impl BtErrorKind {
    /// 这个错误意味着适配器现在处于什么状态。`None` 表示它只说明这一次操作失败，
    /// 不代表适配器不可用（资源被占用、设备没连上、未知错误）——不能拿它去改适配器状态。
    pub(crate) fn adapter_state(self) -> Option<BleAdapterState> {
        match self {
            Self::DisabledByPolicy | Self::ConsentRequired | Self::AccessDenied => {
                Some(BleAdapterState::Unauthorized)
            }
            Self::NotSupported | Self::TransportNotSupported => Some(BleAdapterState::Unsupported),
            Self::RadioNotAvailable | Self::DisabledByUser => Some(BleAdapterState::PoweredOff),
            Self::Success | Self::ResourceInUse | Self::DeviceNotConnected | Self::OtherError | Self::Unknown => None,
        }
    }

    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::Success => "Success",
            Self::RadioNotAvailable => "RadioNotAvailable",
            Self::ResourceInUse => "ResourceInUse",
            Self::DeviceNotConnected => "DeviceNotConnected",
            Self::OtherError => "OtherError",
            Self::DisabledByPolicy => "DisabledByPolicy",
            Self::NotSupported => "NotSupported",
            Self::DisabledByUser => "DisabledByUser",
            Self::ConsentRequired => "ConsentRequired",
            Self::TransportNotSupported => "TransportNotSupported",
            Self::AccessDenied => "E_ACCESSDENIED",
            Self::Unknown => "Unknown",
        }
    }
}

/// 射频电源状态 → 适配器状态。`radio` 为 `None` 表示没拿到 `Radio` 句柄或状态读不出来。
/// 只有明确读到「开」才是 `PoweredOn`；其余一律 fail-closed。
pub(crate) fn adapter_state_for_radio(radio: Option<RadioKind>, le_supported: bool) -> BleAdapterState {
    if !le_supported {
        return BleAdapterState::Unsupported;
    }
    match radio {
        Some(RadioKind::On) => BleAdapterState::PoweredOn,
        Some(RadioKind::Off | RadioKind::Disabled | RadioKind::Unknown) | None => BleAdapterState::PoweredOff,
    }
}

/// 启动时拿不到确定的射频状态：后台重探的退避。探完这些次数就停。
pub(crate) const RECOVERY_BACKOFF: [Duration; 6] = [
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(5),
    Duration::from_secs(10),
    Duration::from_secs(30),
];

/// 扫描被系统异常停掉、而射频仍然开着：自动重启 watcher 的退避。重启满这些次数就停。
pub(crate) const SCAN_RESTART_BACKOFF: [Duration; 3] = [
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
];

/// 后台恢复的预算（随核心状态锁保护）。
#[derive(Default)]
pub(super) struct Recovery {
    probes: u8,
    restarts: u8,
}

impl Recovery {
    fn next_probe_delay(&mut self) -> Option<Duration> {
        let delay = RECOVERY_BACKOFF.get(self.probes as usize).copied();
        self.probes = self.probes.saturating_add(1);
        delay
    }

    fn next_restart_delay(&mut self) -> Option<Duration> {
        let delay = SCAN_RESTART_BACKOFF.get(self.restarts as usize).copied();
        self.restarts = self.restarts.saturating_add(1);
        delay
    }

    fn reset_restarts(&mut self) {
        self.restarts = 0;
    }
}

/// 退避等待：每 25 ms 看一眼后端有没有停机，停机了立刻返回。只在后台任务里用。
pub(crate) fn sleep_unless(shut_down: impl Fn() -> bool, total: Duration) {
    let deadline = Instant::now() + total;
    while !shut_down() {
        let now = Instant::now();
        if now >= deadline {
            return;
        }
        std::thread::sleep((deadline - now).min(Duration::from_millis(25)));
    }
}

impl<T: Transport> BackendCore<T> {
    /// 一次后台重探之前的退避。返回 `None` 表示不必再探：后端已停机、射频已经回来了，
    /// 或者探满了次数。
    pub(crate) fn recovery_probe_delay(&self) -> Option<Duration> {
        let mut st = self.lock();
        if st.shut_down || st.adapter_state == BleAdapterState::PoweredOn {
            return None;
        }
        st.recovery.next_probe_delay()
    }

    /// 上层明确要求开始一次扫描（而不是系统停掉后的自动重启）：重置自动重启的预算。
    pub(crate) fn note_scan_requested(&self) {
        if self.role != Role::Central {
            return;
        }
        self.lock().recovery.reset_restarts();
    }

    /// watcher 报告自己停了。`scan_gen` 是那个 watcher 的代次：
    /// - 这一代扫描已经不在进行（我们主动停的，或者是早就换掉的旧 watcher 迟到的一声）→ `false`；
    /// - 这一代扫描本该还在进行却被停了 → 异常停止：核心把这一代作废（之后的发现结果一律丢弃），
    ///   返回 `true`，由适配层去清 watcher 缓存、重探射频并决定要不要重启。
    pub(crate) fn scan_stopped(&self, scan_gen: u64) -> bool {
        if self.role != Role::Central {
            return false;
        }
        let mut st = self.lock();
        if st.shut_down {
            return false;
        }
        if !st.central.scan_is_live(scan_gen) {
            return false;
        }
        // 异常停止：这一代作废，但记着「是被系统停的」，后台恢复才被允许重启它。
        st.central.scan_active = false;
        st.central.aborted = true;
        true
    }

    /// 异常停止之后的自动重启：只有最近一代确实是被系统停掉、且上层之后没有另外开扫或
    /// 主动停扫时才重启（预算由 [`Self::scan_restart_delay`] 记）。返回新扫描的代次。
    #[cfg(any(target_os = "windows", test))]
    pub(crate) fn restart_scan(&self, service: ServiceId) -> Option<u64> {
        if self.role != Role::Central {
            return None;
        }
        let mut st = self.lock();
        if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn || !st.central.aborted {
            return None;
        }
        Some(st.central.start_scan(service))
    }

    /// 最近一代扫描是否仍带着「被系统异常停掉」的记号（后台恢复据此决定要不要再试）。
    #[cfg(target_os = "windows")]
    pub(crate) fn scan_was_aborted(&self) -> bool {
        self.lock().central.aborted
    }

    /// watcher 没能起来：只把 `scan_gen` 这一代作废（#616）。`scan_gen` 已经不是当前仍在进行
    /// 的一代（上层后来停过扫、或另外开了新扫描，旧异步结果晚到）时什么都不做，返回 `false`。
    /// 命中现役这一代时返回 `true`：`keep_aborted` 为真（这次本来就是异常停止后的自动重启）
    /// 重新带上「是被系统停的」记号，后台恢复还能再试一次；上层明确要求的那次失败就不带。
    #[cfg(any(target_os = "windows", test))]
    pub(crate) fn scan_launch_failed(&self, scan_gen: u64, keep_aborted: bool) -> bool {
        if self.role != Role::Central {
            return false;
        }
        let mut st = self.lock();
        if st.shut_down || !st.central.scan_is_live(scan_gen) {
            return false;
        }
        st.central.scan_active = false;
        st.central.aborted = keep_aborted;
        true
    }

    /// 扫描被系统异常停掉之后，下一次自动重启要等多久。返回 `None` 表示不再重启
    /// （后端已停机、上层已经另外开了一次扫描、或者重启满了次数）。
    pub(crate) fn scan_restart_delay(&self) -> Option<Duration> {
        if self.role != Role::Central {
            return None;
        }
        let mut st = self.lock();
        if st.shut_down {
            return None;
        }
        st.recovery.next_restart_delay()
    }

    /// #603：平台扫描异常停止且不再重启（预算用尽或重启排不上线程池），适配器仍开着：
    /// 一次性消费 `aborted` 标记并发 `ScanningStopped` 事件，保证同一次停摆只报一次。
    /// 若上层已经主动停扫 / 另外开扫（`aborted` 已清、`scan_active` 已恢复），或射频已不在 `PoweredOn`
    /// （那种情况走 `AdapterStateChanged`），返回 `false` 且不发事件。
    pub(crate) fn notify_scan_abandoned(&self, reason: BleScanStopReason) -> bool {
        if self.role != Role::Central {
            return false;
        }
        let mut st = self.lock();
        if st.shut_down
            || st.adapter_state != BleAdapterState::PoweredOn
            || st.central.scan_active
            || !st.central.aborted
        {
            return false;
        }
        st.central.aborted = false;
        emit(&self.events, BlePlatformEvent::ScanningStopped { reason });
        true
    }

    /// 后台任务里的退避等待；后端停机时立刻返回。
    pub(crate) fn sleep(&self, total: Duration) {
        sleep_unless(|| self.lock().shut_down, total);
    }

    /// 这一代扫描是否还在进行（`windows.rs` 安装 watcher 前后核对代次归属用，#616）。
    pub(crate) fn scan_is_live(&self, scan_gen: u64) -> bool {
        self.lock().central.scan_is_live(scan_gen)
    }
}
