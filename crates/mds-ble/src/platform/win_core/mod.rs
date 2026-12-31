//! Windows 后端的平台无关核心（#549 / #550 / #551 / #552 / #593 / #603 / #616）。
//!
//! [`super::windows`] 只保留 WinRT 调用，经 [`backend::Transport`] 把平台 I/O 交给这里调度。
//! 本模块不依赖任何 WinRT 类型，所以三平台都能编译；离线测试用可控替身实现 `Transport`，
//! 跑的就是 Windows 上真实走的那份实现。
//!
//! 写入契约（与 macOS / Linux 后端、Swift `MatchRoomBluetoothPeerOutbox` 一致）：
//! - 每条对端链路同一时刻只有一片在途。在途期间 `write_fragment` 返回 `Backpressured`，
//!   调用方必须在收到该对端的 `ReadyToWrite` 后重发同一片；后端不留存被反压的片。
//! - `Accepted` 表示后端接管了这一片：要么按序恰好送达一次，要么显式断链
//!   （`PeerDisconnected`）。BT-SAR 重组器把重复片和乱序一律当作链路损坏，
//!   所以结果不确定的超时绝不重发，只断链。
//! - 事件按状态变更的顺序发出：同一个对端的 `PeerConnected` 一定早于它的
//!   `FragmentReceived`，`PeerDisconnected` 一定晚于它之前收到的所有分片。

pub(crate) mod adapter;
pub(crate) mod adv;
pub(crate) mod backend;
pub(crate) mod links;
pub(crate) mod pool;
pub(crate) mod roster;
pub(crate) mod send;

#[cfg(test)]
mod adapter_tests;
#[cfg(test)]
mod adv_tests;
#[cfg(test)]
mod backend_tests;
#[cfg(test)]
mod fake;
#[cfg(test)]
mod open_tests;
#[cfg(test)]
mod write_tests;

#[cfg(target_os = "windows")]
pub(crate) use adapter::{adapter_state_for_radio, BtErrorKind, RadioKind};
pub(crate) use links::{OpenFailure, OpenedLink};

use std::time::Duration;

/// 128-bit 服务 UUID，按文本十六进制的大端序解释（与 `GUID::from_u128` 一致）。
pub(crate) type ServiceId = u128;

/// 解析服务 UUID（带或不带花括号与连字符都接受）；格式不对返回 `None`，绝不 panic。
pub(crate) fn parse_uuid(uuid_str: &str) -> Option<ServiceId> {
    let trimmed = uuid_str.trim();
    let body = trimmed
        .strip_prefix('{')
        .and_then(|rest| rest.strip_suffix('}'))
        .unwrap_or(trimmed);
    if body.len() == 36 && body.bytes().all(|b| b.is_ascii()) {
        // 严格的 8-4-4-4-12 写法；位置不对直接拒绝，不落到下面的宽松分支。
        let bytes = body.as_bytes();
        let groups: [&[u8]; 5] = [&bytes[..8], &bytes[9..13], &bytes[14..18], &bytes[19..23], &bytes[24..36]];
        let dashes_ok = bytes[8] == b'-' && bytes[13] == b'-' && bytes[18] == b'-' && bytes[23] == b'-';
        let hex_ok = groups.iter().all(|g| g.iter().all(|b| b.is_ascii_hexdigit()));
        if !(dashes_ok && hex_ok) {
            return None;
        }
        let hex: String = body.chars().filter(|c| *c != '-').collect();
        return u128::from_str_radix(&hex, 16).ok();
    }
    let hex: String = body.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    u128::from_str_radix(&hex, 16).ok()
}

/// Swift `MatchRoomBluetoothLimits.sendStallTimeout` 的默认值。
/// 后端只读这条契约：单片写超时必须严格小于它，否则 Swift 会先把健康对端误判成 `sendStalled`。
pub(crate) const SWIFT_SEND_STALL_TIMEOUT: Duration = Duration::from_secs(2);

/// 单片平台写的生产超时（#549 / #550）。原先 Central 5 秒、Peripheral 3 秒，都超过 Swift 的
/// 2 秒滞留超时：慢对端会被 Swift 先摘掉，排在其后的健康对端还跟着被误判。
/// 留出的 0.5 秒给事件投递与引擎 `step()`。
pub(crate) const SEND_TIMEOUT: Duration = Duration::from_millis(1500);

// 编译期守住预算：谁把 SEND_TIMEOUT 调到 Swift 滞留超时以上，测试构建与 Windows 构建直接失败。
// （这条断言要到 codegen / 测试构建才求值；只做类型检查的 cargo check 看不到它。）
const _: () = assert!(
    SEND_TIMEOUT.as_millis() < SWIFT_SEND_STALL_TIMEOUT.as_millis(),
    "send timeout must stay below the Swift sendStallTimeout"
);
// 同一条预算再用类型卡一次：数组长度在类型检查阶段就会被求值，所以连跨目标的 cargo check 也拦得住。
// 预算被打破时这里的报错是 E0308（`[(); 1]` 对不上 `[(); 0]`），看这一行就知道原因。
const _: [(); 1] = [(); (SEND_TIMEOUT.as_millis() < SWIFT_SEND_STALL_TIMEOUT.as_millis()) as usize];

/// 发送线程池的线程数上限。一条链路的在途写同一时刻只占一个线程，所以这个数也是
/// 「同时有在途写的对端数」的上限；超出的对端在自己的门闩上排队，不会互相阻塞。
pub(crate) const MAX_SEND_WORKERS: usize = 8;

/// 每个线程池排队任务数的上限；满了以后新任务被拒收，由调用方按「这一片没发出」处理。
/// 发送侧一个对端同一时刻最多排一片，所以它同时限住了「有片排队的对端数」。
pub(crate) const MAX_POOL_QUEUE: usize = 64;

/// 链路线程池的线程数上限（#551）。建链、读元数据、释放句柄都排在这里；
/// 每个任务同一时刻只连一个对端，所以它也是「同时在建的链路数」的上限。
pub(crate) const MAX_LINK_WORKERS: usize = 8;

/// 链路线程池排队任务数的上限。排满时新的 `open_link` 立刻按失败收尾（上层照常收到
/// `PeerDisconnected`，不会干等），新的广告不再读元数据（下一帧再来）。
pub(crate) const MAX_LINK_QUEUE: usize = 32;

/// 同一个地址两次「连上去读元数据」之间的最小间隔。读失败时按它重试，
/// 不跟着对方的广播频率空转，也不会无限快地重试。
pub(crate) const DISCOVERY_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// 一次建链（从解析设备到 CCCD 订阅完成）的总期限（#551）。
/// 原先各步超时相加最坏约 56 秒且全程占着调用线程；现在调用线程不等，但总时长仍有上界：
/// 到期即按超时断链，上层不会一直占着一个「在建」名额。
pub(crate) const OPEN_LINK_TIMEOUT: Duration = Duration::from_secs(15);

/// Peripheral 首次建树（CreateAsync + 3× CreateCharacteristicAsync + StartAdvertising）的总期限（#593）。
/// 跑在有界线程池工作线程上，每一步另受 GATT_SETUP_TIMEOUT（10s）与 `still_wanted` 约束。
pub(crate) const GATT_SERVER_BUILD_TIMEOUT: Duration = Duration::from_secs(30);

/// 后端所有超时与退避参数。生产用 [`Timings::default`]，测试注入缩短的值。
#[derive(Clone, Debug)]
pub(crate) struct Timings {
    /// 单片平台写的超时（Peripheral 单播通知与 Central 带响应写共用）。
    pub send_timeout: Duration,
    /// 一次建链 / 一次读元数据的总期限。
    pub open_timeout: Duration,
    /// 同一个地址两次「连上去读元数据」之间的最小间隔。
    pub discovery_retry: Duration,
    /// Peripheral 首次建树 GATT 服务的总期限（工作线程上执行，#593）。
    pub gatt_build_timeout: Duration,
    /// 线程池线程空闲多久后退出。
    pub worker_idle: Duration,
}

impl Default for Timings {
    fn default() -> Self {
        Self {
            send_timeout: SEND_TIMEOUT,
            open_timeout: OPEN_LINK_TIMEOUT,
            discovery_retry: DISCOVERY_RETRY_INTERVAL,
            gatt_build_timeout: GATT_SERVER_BUILD_TIMEOUT,
            worker_idle: Duration::from_secs(10),
        }
    }
}

#[cfg(test)]
impl Timings {
    /// 测试用：线程很快退出，方便断言资源回收。
    pub(crate) fn for_tests() -> Self {
        Self {
            send_timeout: Duration::from_millis(600),
            open_timeout: Duration::from_secs(5),
            discovery_retry: Duration::from_millis(150),
            gatt_build_timeout: Duration::from_secs(10),
            worker_idle: Duration::from_millis(150),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CHAR_ROOM_META_UUID;

    /// `windows.rs` 的源码守卫。原先只跑在 Windows runner 上，现在三平台都跑。
    #[test]
    fn windows_source_enforces_strict_unicast_and_service_lifetime_contracts() {
        // The Windows runner checks out with CRLF and include_str! reads the raw bytes, so the
        // multi-line needles and the "\n    }\n" function-end markers below only match after
        // normalising to LF (the first Windows run of this guard failed exactly there).
        let src = include_str!("../windows.rs").replace("\r\n", "\n");
        let src = src.as_str();
        // Split needles via concat! so the needle never matches its own literal.
        // 1-arg NotifyValueAsync notifies every subscriber; it must never be used.
        let broadcast_notify = concat!(".NotifyValue", "Async(");
        assert!(!src.contains(broadcast_notify));
        assert!(src.contains("NotifyValueForSubscribedClientAsync"));

        // stop_advertising 委托核心停播并作废在途建树代次；平台侧 stop_server_advertising 只 StopAdvertising，
        // 绝不 drop/take provider 或拆订阅者与句柄（#593）。
        let stop_start = src.find("    fn stop_advertising(&self) {").unwrap();
        let stop_end = src[stop_start..].find("    fn start_scanning(").unwrap() + stop_start;
        let stop_body = &src[stop_start..stop_end];
        assert!(stop_body.contains("self.core.stop_advertising()"));
        assert!(!stop_body.contains("wait_op!"));
        let pstop_start = src.find("    fn stop_server_advertising(&self, handles: &WinServerHandles) {").unwrap();
        let pstop_end = src[pstop_start..].find("\n    }\n").unwrap() + pstop_start;
        let pstop_body = &src[pstop_start..pstop_end];
        assert!(pstop_body.contains("StopAdvertising()"));
        for forbidden in [".take()", "clear()", ".remove(", "Close(", "Remove"] {
            assert!(
                !pstop_body.contains(forbidden),
                "stop_server_advertising must not contain {forbidden}"
            );
        }

        // #550：不再有跨对端共享的单写线程；两种角色的写都经核心按对端调度，
        // write_fragment 自己绝不等待 WinRT。
        assert!(!src.contains("mds-ble-win-write"));
        assert!(!src.contains("CentralWriteJob"));
        let write_start = src
            .find("    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {")
            .unwrap();
        let write_end = src[write_start..].find("    fn negotiated_mtu_payload(").unwrap() + write_start;
        let write_body = &src[write_start..write_end];
        assert!(write_body.contains("self.core.write_fragment(peer_id, fragment)"));
        assert!(!write_body.contains("wait_op!"));

        // Legacy IAsyncOperation::get() is removed in windows 0.62.2; all handlers must be removable.
        let legacy_get = concat!(".g", "et()");
        assert!(!src.contains(legacy_get));

        // #551：open_link / close_link / stop_scanning 的调用线程不再等任何 WinRT 异步操作
        // （它们可能在 Swift FFI 锁内）；适配层里不再有临时线程，建链与发现都排进有界的链路线程池。
        for (start_needle, end_needle) in [
            ("    fn stop_scanning(&self) {", "    fn open_link(&self, peer_id: u64) -> bool {"),
            ("    fn open_link(&self, peer_id: u64) -> bool {", "    fn close_link("),
            ("    fn close_link(&self, peer_id: u64) {", "    fn write_fragment("),
        ] {
            let start = src.find(start_needle).unwrap_or_else(|| panic!("missing {start_needle}"));
            let end = src[start..].find(end_needle).unwrap() + start;
            let body = &src[start..end];
            for blocking in ["wait_op!", "wait_future(", "wait_step!"] {
                assert!(!body.contains(blocking), "{start_needle} must not block on {blocking}");
            }
        }
        assert!(!src.contains("std::thread::Builder"), "no ad-hoc threads: everything goes through the pools");
        // MaintainConnection 只在真正开链的那一步设置；读元数据的发现路径读完就放开连接。
        let keep = "SetMaintainConnection(true)";
        assert_eq!(src.matches(keep).count(), 1, "{keep} belongs to open_session only");
        let session_fn = src.find("    fn open_session(").unwrap();
        let session_end = src[session_fn..].find("\n    }\n").unwrap() + session_fn;
        let keep_at = src.find(keep).unwrap();
        assert!(session_fn < keep_at && keep_at < session_end, "{keep} moved out of open_session");

        // #552：射频监听只在一处登记（attach_radio_listener），不会重复挂；没有「读不到射频就当
        // PoweredOn」的乐观回退；权限 / 策略 / 不支持各有各的错误类别；异常停止的收尾（重探、
        // 重启）都在线程池上，WinRT 回调线程里不等。
        let listener = ".StateChanged(&TypedEventHandler::new(";
        assert_eq!(src.matches(listener).count(), 1, "exactly one radio StateChanged listener");
        let attach_at = src.find("    fn attach_radio_listener(&self, radio: Radio) {").unwrap();
        let attach_end = src[attach_at..].find("\n    }\n").unwrap() + attach_at;
        let listener_at = src.find(listener).unwrap();
        assert!(attach_at < listener_at && listener_at < attach_end, "the listener belongs to attach_radio_listener");
        assert!(!src.contains("None if le_ok"), "never report PoweredOn when the radio state is unknown");
        let stopped_at = src
            .find("            let s_token = watcher\n                .Stopped(&TypedEventHandler::new(")
            .unwrap();
        let stopped_end = src[stopped_at..].find("            watcher.Start()").unwrap() + stopped_at;
        let stopped_body = &src[stopped_at..stopped_end];
        for blocking in ["wait_op!", "wait_future(", "wait_step!"] {
            assert!(!stopped_body.contains(blocking), "the Stopped handler must not block on {blocking}");
        }
        for kind in [
            "DisabledByPolicy",
            "ConsentRequired",
            "RadioNotAvailable",
            "DisabledByUser",
            "TransportNotSupported",
            "from_win32(5)",
        ] {
            assert!(src.contains(kind), "missing {kind}");
        }

        for remove_api in [
            "RemoveValueChanged",
            "RemoveConnectionStatusChanged",
            "RemoveWriteRequested",
            "RemoveSubscribedClientsChanged",
            "RemoveStateChanged",
            "RemoveReceived",
            "RemoveStopped",
        ] {
            assert!(src.contains(remove_api), "missing {remove_api}");
        }
    }

    /// #616：`windows.rs` 里 watcher 安装、旧 Stopped 清理与后台重启都必须按 scan_gen 对号。
    #[test]
    fn windows_source_binds_watcher_lifecycle_and_launch_failures_to_scan_generation() {
        let src = include_str!("../windows.rs").replace("\r\n", "\n");
        let src = src.as_str();
        let launch_start = src.find("    fn launch_watcher(&self, target_guid: GUID, scan_gen: u64) -> bool {").unwrap();
        let launch_end = src[launch_start..].find("    fn on_watcher_stopped(").unwrap() + launch_start;
        let launch_body = &src[launch_start..launch_end];
        assert!(
            launch_body.matches("self.core.scan_is_live(scan_gen)").count() >= 2,
            "launch_watcher must check scan_is_live before taking the old watcher and again before installing"
        );
        assert!(launch_body.contains("guard.watcher_gen = Some(scan_gen)"));

        let stopped_start = src.find("    fn on_watcher_stopped(").unwrap();
        let stopped_end = src[stopped_start..].find("    fn schedule_scan_restart(").unwrap() + stopped_start;
        let stopped_body = &src[stopped_start..stopped_end];
        let gate_at = stopped_body.find("if guard.watcher_gen == Some(scan_gen) {").unwrap();
        let clear_at = stopped_body.find("guard.watcher = None;").unwrap();
        assert!(gate_at < clear_at, "on_watcher_stopped must only clear a watcher cache owned by scan_gen");

        assert!(src.contains("self.core.scan_launch_failed(scan_gen, true);"));
        assert!(src.contains("self.core.scan_launch_failed(scan_gen, false);"));
        assert!(!src.contains("self.core.scan_launch_failed(true)"));
        assert!(!src.contains("self.core.scan_launch_failed(false)"));
    }

    /// #593：start_advertising 调用线程（Swift FFI box.lock 内）绝不执行 WinRT 异步等待；
    /// CreateAsync / CreateCharacteristicAsync 只在 Transport::build_server 中（由核心排到链路线程池）。
    #[test]
    fn windows_source_builds_peripheral_gatt_off_caller_thread() {
        let src = include_str!("../windows.rs").replace("\r\n", "\n");
        let strip_comments = |text: &str| -> String {
            text.lines()
                .map(|line| line.split("//").next().unwrap_or(""))
                .collect::<Vec<_>>()
                .join("\n")
        };
        let clean = strip_comments(&src);
        let clean = clean.as_str();

        let start_at = clean.find("    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {").unwrap();
        let stop_at = clean[start_at..].find("    fn stop_advertising(&self) {").unwrap() + start_at;
        let body = &clean[start_at..stop_at];
        assert!(body.contains("self.core.start_advertising("), "start_advertising must delegate to core");
        for blocking in ["wait_op!", "wait_future(", "CreateAsync", "CreateCharacteristicAsync"] {
            assert!(!body.contains(blocking), "start_advertising must not call {blocking} on caller thread");
        }

        let bs_at = clean.find("    fn build_server(").unwrap();
        let bs_end = clean[bs_at..].find("    fn start_server_advertising(").unwrap() + bs_at;
        let bs_body = &clean[bs_at..bs_end];
        assert!(bs_body.contains("GattServiceProvider::CreateAsync"));
        assert!(bs_body.contains("CreateCharacteristicAsync"));
        assert!(bs_body.contains("StartAdvertisingWithParameters"));
        assert!(bs_body.contains("still_wanted"));
    }

    /// #603：扫描被系统停掉且放弃重启 / 重启排不上线程池时，不能只写日志，必须通知核心上报扫描停止。
    #[test]
    fn windows_source_reports_abandoned_scan_instead_of_only_logging() {
        let src = include_str!("../windows.rs").replace("\r\n", "\n");
        let src = src.as_str();
        let sched_start = src.find("    fn schedule_scan_restart(").unwrap();
        let sched_end = src[sched_start..].find("impl BlePlatformBackend for WindowsBleBackend").unwrap() + sched_start;
        let sched_body = &src[sched_start..sched_end];
        assert!(
            sched_body.matches(".notify_scan_abandoned(").count() >= 2,
            "both budget exhaustion and unschedulable restart must notify the core (notify_scan_abandoned)"
        );
        assert!(sched_body.contains("BleScanStopReason::RestartBudgetExhausted"));
        assert!(sched_body.contains("BleScanStopReason::AbnormalStop"));
    }

    /// #602：macOS 桥接与 Linux BlueZ 后端的发现/建链契约必须与 Windows「每扫描会话首报、断链后可再报、
    /// open_link 失败有回调、元数据读取不吞掉 open_link 通知订阅」对齐（三平台都跑的源码守卫）。
    #[test]
    fn macos_and_linux_discovery_lifecycle_matches_cross_platform_contract() {
        let m = include_str!("../macos_cb.m").replace("\r\n", "\n");
        let m_clean = m
            .lines()
            .map(|l| l.split("//").next().unwrap_or(""))
            .collect::<Vec<_>>()
            .join("\n");
        let m_src = m_clean.as_str();

        let dc_start = m_src.find("- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:").unwrap();
        let dc_end = m_src[dc_start..].find("- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:").unwrap() + dc_start;
        let dc_body = &m_src[dc_start..dc_end];
        assert!(!dc_body.contains("else if (rec.wantOpenLink"),
            "open_link must not be skipped just because RoomMeta was not read first");
        assert!(dc_body.contains("[self failOpenLinkIfRequested:rec peripheral:peripheral detail:"));

        let uv_start = dc_end;
        let uv_end = m_src[uv_start..].find("- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:").unwrap() + uv_start;
        let uv_body = &m_src[uv_start..uv_end];
        let discover_cb = uv_body.find("self.onDiscover(self.ctx").unwrap();
        let notify_after = uv_body[discover_cb..].find("setNotifyValue:YES").unwrap() + discover_cb;
        assert!(discover_cb < notify_after, "meta read completion must still subscribe notify when wantOpenLink is set");
        assert!(uv_body.contains("rec.wantOpenLink && rec.notifyChar && !rec.notifyActive"));

        for fn_sig in [
            "- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:",
            "- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:",
        ] {
            let s = m_src.find(fn_sig).unwrap();
            let e = m_src[s..].find("\n}\n").unwrap() + s;
            let body = &m_src[s..e];
            assert!(body.contains("rec.metaDelivered = NO;"), "{fn_sig} must reset metaDelivered so link reappearance can re-report");
            assert!(body.contains("rec.wantOpenLink = NO;"), "{fn_sig} must clear wantOpenLink");
        }

        let scan_start = m_src.find("uint8_t mds_cb_start_scanning(").unwrap();
        let scan_end = m_src[scan_start..].find("void mds_cb_stop_scanning(").unwrap() + scan_start;
        assert!(m_src[scan_start..scan_end].contains("rec.metaDelivered = NO;"),
            "a new macOS scan session must allow re-reporting known peers once like Windows/Linux");

        let l = include_str!("../linux.rs").replace("\r\n", "\n");
        assert!(l.contains("discovered_devices.retain(|_, pid| *pid != peer_id);"),
            "Linux close_link must clear discovered_devices entry so a later ad can be discovered again");
    }

    /// 测试替身自身的防吞事件回归：并发事件乱序完成时，`next_matching` 跳过的事件必须保留且顺序不乱。
    #[test]
    fn rig_matching_helpers_never_swallow_skipped_events() {
        use super::backend::Role;
        use super::fake::rig_starting_at;
        use crate::{BleAdapterState, BlePlatformEvent};

        fn disc(id: u64) -> BlePlatformEvent {
            BlePlatformEvent::PeerDiscovered {
                peer_id: id,
                meta_bytes: vec![id as u8; 4],
                rssi: Some(-50),
            }
        }

        // 1. B 先于 A 到达：读 A 时跳过 B，B 绝不被吞（断言 drain 立即拿到 B，不等超时）。
        let rig1 = rig_starting_at(Role::Central, Timings::for_tests(), BleAdapterState::PoweredOn);
        rig1.core.events.send(disc(202)).unwrap();
        rig1.core.events.send(disc(101)).unwrap();
        assert_eq!(rig1.expect_discovered(101), vec![101u8; 4]);
        let remaining1 = rig1.drain();
        assert!(
            remaining1.iter().any(|e| matches!(e, BlePlatformEvent::PeerDiscovered { peer_id: 202, .. })),
            "event skipped by expect_discovered must remain readable instead of being swallowed (got {remaining1:?})"
        );
        rig1.settled();

        // 2. 缓冲区里的匹配项直接返回（不访问通道）；跳过的 Log 与发现按原 FIFO 顺序经 next() 读回。
        let rig2 = rig_starting_at(Role::Central, Timings::for_tests(), BleAdapterState::PoweredOn);
        rig2.core.events.send(BlePlatformEvent::Log("first-log".to_owned())).unwrap();
        rig2.core.events.send(disc(51)).unwrap();
        rig2.core.events.send(disc(52)).unwrap();
        assert_eq!(rig2.expect_discovered(52), vec![52u8; 4]);
        assert_eq!(rig2.next("first-log"), BlePlatformEvent::Log("first-log".to_owned()));
        assert_eq!(rig2.expect_discovered(51), vec![51u8; 4]);
        rig2.quiet("all events consumed exactly once in order");
        rig2.settled();

        // 3. 连续两个已缓存对端：expect_discovered 第二次直接从缓存返回，不再碰通道。
        let rig3 = rig_starting_at(Role::Central, Timings::for_tests(), BleAdapterState::PoweredOn);
        rig3.core.events.send(disc(62)).unwrap();
        rig3.core.events.send(disc(61)).unwrap();
        assert_eq!(rig3.expect_discovered(61), vec![61u8; 4]);
        assert_eq!(rig3.expect_discovered(62), vec![62u8; 4]);
        // 同样覆盖 expect_link_up / disconnect_reason 共用的 next_matching 路径
        rig3.core.events.send(BlePlatformEvent::PeerConnected { peer_id: 502, mtu_payload: 128 }).unwrap();
        rig3.core.events.send(BlePlatformEvent::PeerConnected { peer_id: 501, mtu_payload: 244 }).unwrap();
        assert_eq!(rig3.expect_link_up(501), 244);
        assert_eq!(rig3.expect_link_up(502), 128);
        rig3.quiet("peer connected events matched out of order without loss");
        rig3.settled();
    }

    #[test]
    fn parse_uuid_handles_formats_and_rejects_garbage_without_panic() {
        let expected: ServiceId = 0x0747_efea_4b19_54f9_b3ab_2bb9_2058_3bd7;
        assert_eq!(parse_uuid(CHAR_ROOM_META_UUID), Some(expected));
        assert_eq!(parse_uuid(&CHAR_ROOM_META_UUID.to_ascii_uppercase()), Some(expected));
        assert_eq!(parse_uuid(&format!("{{{CHAR_ROOM_META_UUID}}}")), Some(expected));
        let compact: String = CHAR_ROOM_META_UUID.chars().filter(|c| *c != '-').collect();
        assert_eq!(parse_uuid(&compact), Some(expected));
        assert_eq!(parse_uuid(&format!("  {CHAR_ROOM_META_UUID}  ")), Some(expected));

        for bad in [
            "",
            "short",
            "0747efea4b1954f9b3ab2bb920583bd",
            "0747efea-4b19-54f9-b3ab-2bb920583bdg",
            "0747efea-4b19-54f9-b3ab-2bb920583bd7extra",
            // 连字符位置不对的 36 字节串必须直接拒绝，不能落到宽松分支被解析成别的 UUID。
            "0747efea4b19-54f9-b3ab-2bb920-583bd7",
            "0747efea-4b1954f9b3ab2bb920583bd7xxx",
            "éééééééééééééééé",
            "中文测试中文测试中文测试中文",
        ] {
            assert!(parse_uuid(bad).is_none(), "should reject {bad:?}");
        }
    }
}
