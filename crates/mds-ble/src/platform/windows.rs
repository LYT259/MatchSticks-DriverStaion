//! Windows WinRT `Windows.Devices.Bluetooth` backend (MIT OR Apache-2.0 via `windows` 0.62).
//!
//! Works in unpackaged Win32 desktop processes (no MSIX/Store manifest required):
//! - Probes `BluetoothAdapter::GetDefaultAsync` (`IsLowEnergySupported`, `IsPeripheralRoleSupported`)
//!   and `Radio::State`, and tracks `Radio::StateChanged` for runtime power transitions.
//! - Central mode: `BluetoothLEAdvertisementWatcher` (128-bit Service UUID) + `BluetoothLEDevice`
//!   + `GattSession::MaxPduSize` + `WriteValueWithResultAndOptionAsync` (`WriteWithResponse`) +
//!   `ValueChanged`. Reading `RoomMeta` at discovery and the whole link setup (device, GATT
//!   resolve, CCCD subscribe) run on the bounded link pool, so neither WinRT callbacks nor the
//!   caller's thread ever wait on WinRT (#551).
//! - Peripheral mode: `GattServiceProvider` + `GattLocalCharacteristic` + strict 2-argument unicast
//!   `NotifyValueForSubscribedClientAsync(buf, client)`. `stop_advertising` only stops advertisement
//!   and never tears down the live GATT service or subscribed clients.
//!
//! This file is only the WinRT adapter. Everything that decides *when* a fragment is sent, which peer a
//! completion belongs to, what a late callback means, or which peers are known / opening / open lives
//! in `super::win_core`, where it runs on every platform under offline tests. Here a platform write
//! or link-setup step is started and awaited on a worker thread (`Transport::notify` /
//! `Transport::write` / `Transport::open_link`); the caller's thread never waits on WinRT
//! (#549 / #550 / #551).

use super::win_core::backend::{BackendCore, Role, SubscribedClientInfo, Transport};
use super::win_core::links::{OpenFailure, OpenedLink};
use super::win_core::send::{SendFailure, SendOutcome};
use super::win_core::{ServiceId, Timings};
use crate::{
    clamp_att_mtu_to_payload, clamp_payload_limit, BleAdapterState, BleGattRole, BlePlatformBackend,
    BlePlatformEvent, BleProbeReport, BleRole, BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use std::fmt;
use std::future::Future;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, Weak};
use std::task::{Context, Poll, Wake, Waker};
use std::time::{Duration, Instant};
use windows::core::{GUID, IInspectable, Ref};
use windows::Devices::Bluetooth::Advertisement::{
    BluetoothLEAdvertisementReceivedEventArgs, BluetoothLEAdvertisementWatcher,
    BluetoothLEAdvertisementWatcherStoppedEventArgs, BluetoothLEScanningMode,
};
use windows::Devices::Bluetooth::GenericAttributeProfile::{
    GattCharacteristic, GattCharacteristicProperties,
    GattClientCharacteristicConfigurationDescriptorValue, GattCommunicationStatus, GattDeviceService,
    GattLocalCharacteristic, GattLocalCharacteristicParameters, GattProtectionLevel,
    GattProtocolError, GattServiceProvider, GattServiceProviderAdvertisementStatus,
    GattServiceProviderAdvertisingParameters, GattSession, GattSubscribedClient,
    GattValueChangedEventArgs, GattWriteOption, GattWriteRequest, GattWriteRequestedEventArgs,
};
use windows::Devices::Bluetooth::{
    BluetoothAdapter, BluetoothAddressType, BluetoothCacheMode, BluetoothConnectionStatus,
    BluetoothError, BluetoothLEDevice,
};
use windows::Devices::Radios::{Radio, RadioState};
use windows::Foundation::{Deferral, TypedEventHandler};
use windows::Storage::Streams::{DataReader, DataWriter, IBuffer};

const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const GATT_SETUP_TIMEOUT: Duration = Duration::from_secs(10);
const WRITE_REQUEST_TIMEOUT: Duration = Duration::from_secs(3);
/// 下面几个是 Central 建链 / 发现里每一步各自的上限；整次建链另有总期限
///（`win_core::OPEN_LINK_TIMEOUT`），每一步实际等的是两者中较小的那个。
const CENTRAL_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const CENTRAL_GATT_TIMEOUT: Duration = Duration::from_secs(8);
const CHAR_DISCOVER_TIMEOUT: Duration = Duration::from_secs(6);
const GATT_READ_TIMEOUT: Duration = Duration::from_secs(5);
const CCCD_TIMEOUT: Duration = Duration::from_secs(5);
const UNSUBSCRIBE_TIMEOUT: Duration = Duration::from_secs(2);

/// `win_core` 解析 UUID，这里只把结果换成 WinRT 的 `GUID`。
fn parse_guid(uuid_str: &str) -> Result<GUID, String> {
    super::win_core::parse_uuid(uuid_str)
        .map(GUID::from_u128)
        .ok_or_else(|| format!("invalid UUID '{uuid_str}'"))
}

fn buffer_from_slice(bytes: &[u8]) -> Result<IBuffer, String> {
    let writer = DataWriter::new().map_err(|e| e.to_string())?;
    writer.WriteBytes(bytes).map_err(|e| e.to_string())?;
    writer.DetachBuffer().map_err(|e| e.to_string())
}

fn slice_from_buffer(buf: &IBuffer) -> Result<Vec<u8>, String> {
    let len = buf.Length().map_err(|e| e.to_string())? as usize;
    let reader = DataReader::FromBuffer(buf).map_err(|e| e.to_string())?;
    let mut out = vec![0u8; len];
    if len > 0 {
        reader.ReadBytes(&mut out).map_err(|e| e.to_string())?;
    }
    Ok(out)
}

struct ThreadWaker(std::thread::Thread);

impl Wake for ThreadWaker {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.0.unpark();
    }
}

/// 等待 WinRT 异步操作的结果：要么拿到了值，要么超时（已取消），要么操作自己报错。
#[derive(Debug)]
enum WaitError {
    /// 超过截止时间，操作已被取消：它有没有生效不可知。
    TimedOut,
    /// 操作以错误结束，或启动参数被拒。
    Failed(String),
}

impl fmt::Display for WaitError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TimedOut => f.write_str("WinRT async operation timed out and was cancelled"),
            Self::Failed(detail) => f.write_str(detail),
        }
    }
}

/// Blocks with a bounded timeout on any `IntoFuture` WinRT async operation without holding any lock.
/// On timeout, `cancel` runs (typically `IAsyncOperation::Cancel`) so a hung GATT op cannot wedge a thread forever.
fn wait_future<T, F, C>(future: F, timeout: Duration, cancel: C) -> Result<T, WaitError>
where
    F: std::future::IntoFuture<Output = windows::core::Result<T>>,
    C: Fn(),
{
    let waker = Waker::from(Arc::new(ThreadWaker(std::thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut fut = std::pin::pin!(future.into_future());
    let deadline = Instant::now() + timeout;
    loop {
        if let Poll::Ready(res) = fut.as_mut().poll(&mut cx) {
            return res.map_err(|e| WaitError::Failed(e.to_string()));
        }
        let now = Instant::now();
        if now >= deadline {
            cancel();
            return Err(WaitError::TimedOut);
        }
        let remaining = deadline.saturating_duration_since(now);
        std::thread::park_timeout(remaining.min(Duration::from_millis(100)));
    }
}

macro_rules! wait_op {
    ($op:expr, $timeout:expr) => {{
        let op_ref = &$op;
        wait_future(op_ref.clone(), $timeout, || {
            let _ = op_ref.Cancel();
        })
    }};
}

/// 等建链 / 发现里的某一步：超时与错误都带上步骤名，上层日志能看出卡在哪一步。
macro_rules! wait_step {
    ($op:expr, $budget:expr, $step:expr) => {{
        let op_ref = &$op;
        wait_future(op_ref.clone(), $budget, || {
            let _ = op_ref.Cancel();
        })
        .map_err(|e| match e {
            WaitError::TimedOut => OpenFailure::TimedOut($step),
            WaitError::Failed(detail) => OpenFailure::Failed {
                step: $step,
                detail,
            },
        })
    }};
}

fn open_failed(step: &'static str, detail: &str) -> OpenFailure {
    OpenFailure::Failed {
        step,
        detail: detail.to_owned(),
    }
}

/// 每个平台步骤之前：先核对这次建链还算不算数（取消 / 停扫换代 / 射频关闭 / 停机），
/// 再算这一步还能等多久。总期限已经到了就不再开始新的步骤。
fn step_budget(
    deadline: Instant,
    cap: Duration,
    step: &'static str,
    still_wanted: &dyn Fn() -> bool,
) -> Result<Duration, OpenFailure> {
    if !still_wanted() {
        return Err(OpenFailure::Cancelled);
    }
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(OpenFailure::TimedOut(step));
    }
    Ok(remaining.min(cap))
}

struct DeferralGuard(Option<Deferral>);

impl Drop for DeferralGuard {
    fn drop(&mut self) {
        if let Some(d) = self.0.take() {
            let _ = d.Complete();
        }
    }
}

fn map_radio_state(st: RadioState) -> BleAdapterState {
    match st {
        RadioState::On => BleAdapterState::PoweredOn,
        // Off / Disabled / Unknown are all fail-closed as PoweredOff (same policy as CoreBluetooth bridge).
        _ => BleAdapterState::PoweredOff,
    }
}

struct AdapterRadioInfo {
    addr: u64,
    le_ok: bool,
    periph_ok: bool,
    radio: Option<Radio>,
    state: BleAdapterState,
}

fn fetch_adapter_radio() -> Result<AdapterRadioInfo, String> {
    let default_op = BluetoothAdapter::GetDefaultAsync()
        .map_err(|e| format!("BluetoothAdapter::GetDefaultAsync start failed: {e}"))?;
    let adapter = wait_op!(default_op, PROBE_TIMEOUT)
        .map_err(|e| format!("BluetoothAdapter::GetDefaultAsync wait failed: {e}"))?;
    let le_ok = adapter.IsLowEnergySupported().unwrap_or(false);
    let periph_ok = adapter.IsPeripheralRoleSupported().unwrap_or(false);
    let addr = adapter.BluetoothAddress().unwrap_or(0);
    let radio = adapter
        .GetRadioAsync()
        .ok()
        .and_then(|op| wait_op!(op, PROBE_TIMEOUT).ok());
    let state = match radio.as_ref().and_then(|r| r.State().ok()) {
        Some(st) => map_radio_state(st),
        None if le_ok => BleAdapterState::PoweredOn,
        None => BleAdapterState::Unsupported,
    };
    Ok(AdapterRadioInfo {
        addr,
        le_ok,
        periph_ok,
        radio,
        state: if le_ok { state } else { BleAdapterState::Unsupported },
    })
}

pub fn probe() -> BleProbeReport {
    match fetch_adapter_radio() {
        Ok(info) => {
            let addr = info.addr;
            let le_ok = info.le_ok;
            let periph_ok = info.periph_ok;
            let state = info.state;
            let powered = state == BleAdapterState::PoweredOn;
            let addr_str = format!(
                "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
                (addr >> 40) & 0xFF,
                (addr >> 32) & 0xFF,
                (addr >> 24) & 0xFF,
                (addr >> 16) & 0xFF,
                (addr >> 8) & 0xFF,
                addr & 0xFF
            );
            BleProbeReport {
                platform: "windows".to_owned(),
                backend: "WinRT Windows.Devices.Bluetooth (windows 0.62)".to_owned(),
                adapter_state: state,
                adapter_name: Some("Windows BluetoothAdapter".to_owned()),
                adapter_address: Some(addr_str),
                supports_central: le_ok,
                supports_peripheral: le_ok && periph_ok,
                supports_unicast_notify: le_ok && periph_ok,
                can_host_direction_a: powered && le_ok && periph_ok,
                can_join_direction_a: powered && le_ok,
                can_host_direction_b: powered && le_ok,
                can_join_direction_b: powered && le_ok && periph_ok,
                bluez_version: None,
                dbus_policy_note: None,
                gpl_libraries_linked: vec![],
                detail: format!("IsLowEnergySupported={le_ok} IsPeripheralRoleSupported={periph_ok}"),
            }
        }
        Err(err) => BleProbeReport {
            platform: "windows".to_owned(),
            backend: "WinRT Windows.Devices.Bluetooth (windows 0.62)".to_owned(),
            adapter_state: BleAdapterState::Unsupported,
            adapter_name: None,
            adapter_address: None,
            supports_central: false,
            supports_peripheral: false,
            supports_unicast_notify: false,
            can_host_direction_a: false,
            can_join_direction_a: false,
            can_host_direction_b: false,
            can_join_direction_b: false,
            bluez_version: None,
            dbus_policy_note: None,
            gpl_libraries_linked: vec![],
            detail: err,
        },
    }
}

/// Peripheral 单播通知的发送目标：通知特征 + 精确的那个订阅客户端。核心不解读，只原样交给
/// [`WinRtTransport::notify`]；永远走 2 参数的 `NotifyValueForSubscribedClientAsync`，
/// 绝不用 1 参数的广播 API。
#[derive(Clone)]
struct WinNotifyTarget {
    char: GattLocalCharacteristic,
    client: GattSubscribedClient,
}

#[derive(Clone, Copy)]
struct CharUuids {
    service: GUID,
    meta: GUID,
    write: GUID,
    notify: GUID,
}

/// Central：怎么找到对端。地址来自广播，UUID 来自当前的扫描目标；核心原样保管、原样送回。
#[derive(Clone)]
struct WinTarget {
    addr: u64,
    addr_type: BluetoothAddressType,
    uuids: CharUuids,
}

/// 一条已打开的 Central 链路在适配层的全部句柄。核心摘链时把它交还给
/// [`WinRtTransport::release_link`]，适配层由此注销回调、放开 `MaintainConnection`、关会话与设备。
#[derive(Clone)]
struct WinLinkHandles {
    device: BluetoothLEDevice,
    session: Option<GattSession>,
    notify_char: GattCharacteristic,
    notify_token: i64,
    conn_token: i64,
}

/// 建链途中的半成品：任何一步失败，析构时把已经拿到的东西全部放回去；
/// 成功的路径先 [`PartialLink::hand_off`] 把句柄取走。
struct PartialLink {
    device: BluetoothLEDevice,
    session: Option<GattSession>,
    notify_char: Option<GattCharacteristic>,
    notify_token: Option<i64>,
    conn_token: Option<i64>,
    handed_off: bool,
}

impl PartialLink {
    fn new(device: BluetoothLEDevice) -> Self {
        Self {
            device,
            session: None,
            notify_char: None,
            notify_token: None,
            conn_token: None,
            handed_off: false,
        }
    }

    fn hand_off(mut self, notify_char: GattCharacteristic) -> WinLinkHandles {
        let notify_token = self
            .notify_token
            .take()
            .expect("ValueChanged is registered before handles are handed off");
        let conn_token = self
            .conn_token
            .take()
            .expect("ConnectionStatusChanged is registered before handles are handed off");
        self.handed_off = true;
        WinLinkHandles {
            device: self.device.clone(),
            session: self.session.take(),
            notify_char,
            notify_token,
            conn_token,
        }
    }
}

impl Drop for PartialLink {
    fn drop(&mut self) {
        if self.handed_off {
            return;
        }
        release_tokens_session_and_device(
            self.notify_char.as_ref(),
            self.notify_token,
            &self.device,
            self.conn_token,
            self.session.take(),
        );
    }
}

/// 注销回调、放开 `MaintainConnection`、关会话与设备。两个 `Option<i64>` 里没有登记过的就是 `None`。
fn release_tokens_session_and_device(
    notify_char: Option<&GattCharacteristic>,
    notify_token: Option<i64>,
    device: &BluetoothLEDevice,
    conn_token: Option<i64>,
    session: Option<GattSession>,
) {
    if let (Some(ch), Some(t)) = (notify_char, notify_token) {
        let _ = ch.RemoveValueChanged(t);
    }
    if let Some(t) = conn_token {
        let _ = device.RemoveConnectionStatusChanged(t);
    }
    if let Some(s) = session {
        let _ = s.SetMaintainConnection(false);
        let _ = s.Close();
    }
    let _ = device.Close();
}

/// 摘链后的收尾。`clear_cccd` 为真时先礼貌地清掉 CCCD Notify，让对端立刻看到退订——
/// 这一步要等平台，所以只在线程池线程上做；线程池排不上或后端在停机时就跳过它，
/// 关会话与设备本身也会让对端断开。
fn release_win_link(mut handles: WinLinkHandles, clear_cccd: bool) {
    if clear_cccd {
        if let Ok(op) = handles
            .notify_char
            .WriteClientCharacteristicConfigurationDescriptorAsync(
                GattClientCharacteristicConfigurationDescriptorValue::None,
            )
        {
            let _ = wait_op!(op, UNSUBSCRIBE_TIMEOUT);
        }
    }
    release_tokens_session_and_device(
        Some(&handles.notify_char),
        Some(handles.notify_token),
        &handles.device,
        Some(handles.conn_token),
        handles.session.take(),
    );
}

fn client_mtu_payload(client: &GattSubscribedClient, session: &GattSession) -> i32 {
    let from_notif = client
        .MaxNotificationSize()
        .ok()
        .map(|n| clamp_payload_limit(n as usize));
    let from_pdu = session
        .MaxPduSize()
        .ok()
        .map(|p| clamp_att_mtu_to_payload(p as usize));
    match (from_notif, from_pdu) {
        (Some(a), Some(b)) => a.min(b),
        (Some(a), None) => a,
        (None, Some(b)) => b,
        (None, None) => 20,
    }
}

fn central_mtu_payload(session: &Option<GattSession>, fallback: i32) -> i32 {
    session
        .as_ref()
        .and_then(|s| s.MaxPduSize().ok())
        .map(|p| clamp_att_mtu_to_payload(p as usize))
        .unwrap_or(fallback)
}

/// `win_core::Transport` 的 WinRT 实现。这里的每个方法都会阻塞到完成或超时，
/// 所以只允许在线程池的工作线程上调用。
struct WinRtTransport {
    /// 构造完成后回填（核心先于后端建好）：建链时要登记通知回调，收尾时要借线程池。
    core: OnceLock<Weak<BackendCore<WinRtTransport>>>,
}

impl WinRtTransport {
    /// Central 第一步：地址 → 设备对象。
    fn connect_device(
        &self,
        target: &WinTarget,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<PartialLink, OpenFailure> {
        const STEP: &str = "device resolve";
        let budget = step_budget(deadline, CENTRAL_CONNECT_TIMEOUT, STEP, still_wanted)?;
        let typed = target.addr_type == BluetoothAddressType::Public
            || target.addr_type == BluetoothAddressType::Random;
        let started = if typed {
            BluetoothLEDevice::FromBluetoothAddressWithBluetoothAddressTypeAsync(
                target.addr,
                target.addr_type,
            )
        } else {
            BluetoothLEDevice::FromBluetoothAddressAsync(target.addr)
        };
        let op = started.map_err(|e| open_failed(STEP, &format!("FromBluetoothAddress start failed: {e}")))?;
        wait_step!(op, budget, STEP)
            .map(PartialLink::new)
            .map_err(|e| match e {
                OpenFailure::Failed { step, detail } => OpenFailure::Failed {
                    step,
                    detail: format!("FromBluetoothAddress failed: {detail}"),
                },
                other => other,
            })
    }

    /// Central：在远端设备上找到目标服务。
    fn discover_service(
        &self,
        device: &BluetoothLEDevice,
        service: GUID,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<GattDeviceService, OpenFailure> {
        const STEP: &str = "service discovery";
        let budget = step_budget(deadline, CENTRAL_GATT_TIMEOUT, STEP, still_wanted)?;
        let op = device
            .GetGattServicesForUuidWithCacheModeAsync(service, BluetoothCacheMode::Uncached)
            .map_err(|e| open_failed(STEP, &format!("GetGattServicesForUuid start failed: {e}")))?;
        let res = wait_step!(op, budget, STEP)?;
        let status = res.Status().ok();
        if status != Some(GattCommunicationStatus::Success) {
            return Err(open_failed(
                STEP,
                &format!("GetGattServicesForUuid status={status:?}"),
            ));
        }
        let services = res
            .Services()
            .map_err(|e| open_failed(STEP, &e.to_string()))?;
        for svc in &services {
            if svc.Uuid().ok() == Some(service) {
                return Ok(svc);
            }
        }
        Err(open_failed(STEP, "service UUID not found on remote device"))
    }

    /// Central：在服务里找到指定 UUID 的特征。
    fn find_remote_char(
        &self,
        svc: &GattDeviceService,
        uuid: GUID,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<GattCharacteristic, OpenFailure> {
        const STEP: &str = "characteristic discovery";
        let budget = step_budget(deadline, CHAR_DISCOVER_TIMEOUT, STEP, still_wanted)?;
        let op = svc
            .GetCharacteristicsForUuidWithCacheModeAsync(uuid, BluetoothCacheMode::Uncached)
            .map_err(|e| open_failed(STEP, &format!("GetCharacteristicsForUuid start failed: {e}")))?;
        let res = wait_step!(op, budget, STEP)?;
        let status = res.Status().ok();
        if status != Some(GattCommunicationStatus::Success) {
            return Err(open_failed(
                STEP,
                &format!("GetCharacteristicsForUuid status={status:?}"),
            ));
        }
        let list = res
            .Characteristics()
            .map_err(|e| open_failed(STEP, &e.to_string()))?;
        for ch in &list {
            if ch.Uuid().ok() == Some(uuid) {
                return Ok(ch);
            }
        }
        Err(open_failed(STEP, "expected characteristic UUID not present"))
    }

    /// Central：拿到（或建一个）会话、保持连接、读出 MTU。只有真正要开链时才走到这里——
    /// 读完元数据就放手的发现路径从不设置 `MaintainConnection`。
    fn open_session(
        &self,
        part: &mut PartialLink,
        svc: &GattDeviceService,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<i32, OpenFailure> {
        const STEP: &str = "session setup";
        let budget = step_budget(deadline, CENTRAL_CONNECT_TIMEOUT, STEP, still_wanted)?;
        let session = match svc.Session().ok() {
            Some(s) => Some(s),
            None => {
                let Some(dev_id) = part.device.BluetoothDeviceId().ok() else {
                    return Err(open_failed(STEP, "BluetoothDeviceId unavailable"));
                };
                let op = GattSession::FromDeviceIdAsync(&dev_id)
                    .map_err(|e| open_failed(STEP, &format!("GattSession::FromDeviceIdAsync start failed: {e}")))?;
                Some(wait_step!(op, budget, STEP)?)
            }
        };
        if let Some(s) = &session {
            // Keep the BLE link alive across idle gaps for the lifetime of the open link.
            let _ = s.SetMaintainConnection(true);
        }
        let mtu_payload = central_mtu_payload(&session, 20);
        part.session = session;
        Ok(mtu_payload)
    }

    fn core_weak(&self) -> Result<Weak<BackendCore<WinRtTransport>>, OpenFailure> {
        const STEP: &str = "register notifications";
        OnceLock::get(&self.core)
            .cloned()
            .ok_or_else(|| open_failed(STEP, "transport is not bound to a core yet"))
    }

    /// Central：登记「对端发来一片」的回调。回调只认（对端, 代次），由核心决定还算不算数。
    fn register_notify(
        &self,
        part: &mut PartialLink,
        notify_char: GattCharacteristic,
        peer_id: u64,
        link_gen: u64,
    ) -> Result<(), OpenFailure> {
        const STEP: &str = "register notifications";
        let weak_core = self.core_weak()?;
        let token = notify_char
            .ValueChanged(&TypedEventHandler::new(
                move |_ch: Ref<'_, GattCharacteristic>,
                      args: Ref<'_, GattValueChangedEventArgs>|
                      -> windows::core::Result<()> {
                    let Some(a) = args.as_ref() else { return Ok(()); };
                    let Ok(buf) = a.CharacteristicValue() else { return Ok(()); };
                    let Ok(bytes) = slice_from_buffer(&buf) else { return Ok(()); };
                    if let Some(core) = weak_core.upgrade() {
                        core.deliver_link_inbound(peer_id, link_gen, bytes);
                    }
                    Ok(())
                },
            ))
            .map_err(|e| open_failed(STEP, &format!("ValueChanged register failed: {e}")))?;
        part.notify_char = Some(notify_char);
        part.notify_token = Some(token);
        Ok(())
    }

    /// Central：登记「对端断开」的回调，带着这一代的代次。
    fn register_connection_status(
        &self,
        part: &mut PartialLink,
        peer_id: u64,
        link_gen: u64,
    ) -> Result<(), OpenFailure> {
        const STEP: &str = "register connection status";
        let weak_core = self.core_weak()?;
        let token = part
            .device
            .ConnectionStatusChanged(&TypedEventHandler::new(
                move |dev: Ref<'_, BluetoothLEDevice>,
                      _args: Ref<'_, IInspectable>|
                      -> windows::core::Result<()> {
                    let disconnected = dev
                        .as_ref()
                        .and_then(|d| d.ConnectionStatus().ok())
                        .is_some_and(|s| s == BluetoothConnectionStatus::Disconnected);
                    if disconnected {
                        if let Some(core) = weak_core.upgrade() {
                            core.tear_link(
                                peer_id,
                                Some(link_gen),
                                "WinRT ConnectionStatusChanged(Disconnected)",
                            );
                        }
                    }
                    Ok(())
                },
            ))
            .map_err(|e| open_failed(STEP, &format!("ConnectionStatusChanged register failed: {e}")))?;
        part.conn_token = Some(token);
        Ok(())
    }

    /// Central：写 CCCD 订阅通知。做完这一步链路才算打开。
    fn subscribe_notify(
        &self,
        notify_char: &GattCharacteristic,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<(), OpenFailure> {
        const STEP: &str = "CCCD subscribe";
        let budget = step_budget(deadline, CCCD_TIMEOUT, STEP, still_wanted)?;
        let op = notify_char
            .WriteClientCharacteristicConfigurationDescriptorAsync(
                GattClientCharacteristicConfigurationDescriptorValue::Notify,
            )
            .map_err(|e| open_failed(STEP, &format!("WriteCCCD start failed: {e}")))?;
        let status = wait_step!(op, budget, STEP)?;
        if status != GattCommunicationStatus::Success {
            return Err(open_failed(STEP, &format!("WriteCCCD status={status:?}")));
        }
        Ok(())
    }
}

impl Transport for WinRtTransport {
    type NotifyTarget = WinNotifyTarget;
    /// Central 带响应写用的远端特征。
    type Link = GattCharacteristic;
    type Target = WinTarget;
    type Handles = WinLinkHandles;

    fn notify(&self, target: &WinNotifyTarget, bytes: &[u8], timeout: Duration) -> SendOutcome {
        // Strict single-client unicast: always pass the exact target GattSubscribedClient handle
        // to the 2-argument NotifyValueForSubscribedClientAsync, never the 1-argument broadcast API.
        let buf = match buffer_from_slice(bytes) {
            Ok(buf) => buf,
            Err(e) => return SendOutcome::Failed(SendFailure::StartFailed(e)),
        };
        let op = match target.char.NotifyValueForSubscribedClientAsync(&buf, &target.client) {
            Ok(op) => op,
            Err(e) => return SendOutcome::Failed(SendFailure::StartFailed(e.to_string())),
        };
        match wait_op!(op, timeout) {
            Ok(res) => match res.Status() {
                Ok(GattCommunicationStatus::Success) => SendOutcome::Delivered,
                // 对端不可达：它已经断开，这一片确定没送出去。
                Ok(GattCommunicationStatus::Unreachable) => {
                    SendOutcome::Failed(SendFailure::Disconnected)
                }
                // 客户端没订阅（或订阅已撤）：通知被拒。
                Ok(GattCommunicationStatus::AccessDenied) => {
                    SendOutcome::Failed(SendFailure::Unsubscribed)
                }
                Ok(other) => SendOutcome::Failed(SendFailure::Rejected(match other {
                    GattCommunicationStatus::ProtocolError => "GattCommunicationStatus::ProtocolError",
                    _ => "GattCommunicationStatus",
                })),
                Err(e) => SendOutcome::Failed(SendFailure::StartFailed(e.to_string())),
            },
            // 超时后操作已取消；它有没有生效不可知，交核心按 fail-closed 断链。
            Err(WaitError::TimedOut) => SendOutcome::Failed(SendFailure::TimedOut),
            Err(WaitError::Failed(detail)) => SendOutcome::Failed(SendFailure::StartFailed(detail)),
        }
    }

    fn write(&self, link: &GattCharacteristic, bytes: &[u8], timeout: Duration) -> SendOutcome {
        let buf = match buffer_from_slice(bytes) {
            Ok(buf) => buf,
            Err(e) => return SendOutcome::Failed(SendFailure::StartFailed(e)),
        };
        let op = match link.WriteValueWithResultAndOptionAsync(&buf, GattWriteOption::WriteWithResponse) {
            Ok(op) => op,
            Err(e) => return SendOutcome::Failed(SendFailure::StartFailed(e.to_string())),
        };
        match wait_op!(op, timeout) {
            Ok(res) => match res.Status() {
                Ok(GattCommunicationStatus::Success) => SendOutcome::Delivered,
                // 对端不可达：这一片没有送达。
                Ok(GattCommunicationStatus::Unreachable) => {
                    SendOutcome::Failed(SendFailure::Disconnected)
                }
                Ok(GattCommunicationStatus::AccessDenied) => {
                    SendOutcome::Failed(SendFailure::Rejected("GattCommunicationStatus::AccessDenied"))
                }
                Ok(GattCommunicationStatus::ProtocolError) => {
                    SendOutcome::Failed(SendFailure::Rejected("GattCommunicationStatus::ProtocolError"))
                }
                Ok(_) => SendOutcome::Failed(SendFailure::Rejected("GattCommunicationStatus")),
                Err(e) => SendOutcome::Failed(SendFailure::StartFailed(e.to_string())),
            },
            // 超时后操作已取消；它有没有生效不可知，交核心按 fail-closed 断链。
            Err(WaitError::TimedOut) => SendOutcome::Failed(SendFailure::TimedOut),
            Err(WaitError::Failed(detail)) => SendOutcome::Failed(SendFailure::StartFailed(detail)),
        }
    }

    /// 建链的全部平台步骤，在线程池的工作线程上：设备 → 服务 → 两个特征 → 会话 →
    /// 两个回调 → CCCD 订阅。每一步之前核对 `still_wanted`；任何一步失败，`part` 析构时
    /// 把已经拿到的东西全部放回去（回调、会话、`MaintainConnection`、设备）。
    fn open_link(
        &self,
        target: &WinTarget,
        peer_id: u64,
        link_gen: u64,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<OpenedLink<GattCharacteristic, WinLinkHandles>, OpenFailure> {
        let mut part = self.connect_device(target, deadline, still_wanted)?;
        let svc = self.discover_service(&part.device, target.uuids.service, deadline, still_wanted)?;
        let write_char = self.find_remote_char(&svc, target.uuids.write, deadline, still_wanted)?;
        let notify_char = self.find_remote_char(&svc, target.uuids.notify, deadline, still_wanted)?;
        let mtu_payload = self.open_session(&mut part, &svc, deadline, still_wanted)?;
        self.register_notify(&mut part, notify_char, peer_id, link_gen)?;
        self.register_connection_status(&mut part, peer_id, link_gen)?;
        let notify_for_cccd = part.notify_char.clone().expect("set by register_notify");
        self.subscribe_notify(&notify_for_cccd, deadline, still_wanted)?;
        Ok(OpenedLink {
            link: write_char,
            handles: part.hand_off(notify_for_cccd),
            mtu_payload,
        })
    }

    /// 扫描发现：连上去读 `RoomMeta`，读完就把连接完全放开——这里从不设置
    /// `MaintainConnection`，`part` 析构时关掉设备；要连等 `open_link` 时再建。
    fn read_meta(&self, target: &WinTarget, deadline: Instant) -> Result<Vec<u8>, OpenFailure> {
        let always = || true;
        let part = self.connect_device(target, deadline, &always)?;
        let svc = self.discover_service(&part.device, target.uuids.service, deadline, &always)?;
        let meta_char = self.find_remote_char(&svc, target.uuids.meta, deadline, &always)?;
        const STEP: &str = "RoomMeta read";
        let budget = step_budget(deadline, GATT_READ_TIMEOUT, STEP, &always)?;
        let op = meta_char
            .ReadValueWithCacheModeAsync(BluetoothCacheMode::Uncached)
            .map_err(|e| open_failed(STEP, &format!("ReadValue start failed: {e}")))?;
        let res = wait_step!(op, budget, STEP)?;
        let status = res.Status().ok();
        if status != Some(GattCommunicationStatus::Success) {
            return Err(open_failed(STEP, &format!("ReadValue status={status:?}")));
        }
        let buf = res.Value().map_err(|e| open_failed(STEP, &e.to_string()))?;
        slice_from_buffer(&buf).map_err(|e| open_failed(STEP, &e))
    }

    /// 核心已经摘掉这条链路：把收尾丢到链路线程池上（那里才有空等 CCCD 清除），立刻返回。
    /// 线程池已停机或已满时就地做不等平台的那一部分。
    fn release_link(&self, _peer_id: u64, _link_gen: u64, handles: WinLinkHandles) {
        let offloaded = OnceLock::get(&self.core)
            .and_then(|weak| weak.upgrade())
            .is_some_and(|core| {
                let handles = handles.clone();
                core.offload(Box::new(move || release_win_link(handles, true)))
            });
        if !offloaded {
            release_win_link(handles, false);
        }
    }
}

/// 只放 WinRT 句柄与两边的同步簿记。适配器状态、地址簿、链路表、每对端的发送门闩都在
/// `BackendCore` 里（那边三平台可测），这里不重复存。
struct WinState {
    shut_down: bool,
    radio: Option<Radio>,
    radio_state_token: Option<i64>,
    // Peripheral GATT server (kept alive across stop_advertising until shutdown).
    service_guid: Option<GUID>,
    provider: Option<GattServiceProvider>,
    meta_char: Option<GattLocalCharacteristic>,
    inbound_char: Option<GattLocalCharacteristic>,
    notify_local: Option<GattLocalCharacteristic>,
    write_token: Option<i64>,
    sub_token: Option<i64>,
    // Central scanner. 扫描代次与地址簿在核心里；这里只有 watcher 和它的回调。
    watcher: Option<BluetoothLEAdvertisementWatcher>,
    watcher_received_token: Option<i64>,
    watcher_stopped_token: Option<i64>,
    scanning_uuid: Option<GUID>,
}

/// 注销回调并停掉 watcher。参数为 `None` 的那几项就是没登记成功的。
fn retire_watcher(
    watcher: Option<BluetoothLEAdvertisementWatcher>,
    r_token: Option<i64>,
    s_token: Option<i64>,
) {
    if let Some(w) = watcher {
        if let Some(t) = r_token {
            let _ = w.RemoveReceived(t);
        }
        if let Some(t) = s_token {
            let _ = w.RemoveStopped(t);
        }
        let _ = w.Stop();
    }
}

fn lock_win_state(m: &Mutex<WinState>) -> MutexGuard<'_, WinState> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn session_device_key(session: &GattSession) -> Option<String> {
    let dev_id = session.DeviceId().ok()?;
    let key = dev_id.Id().ok()?.to_string();
    if key.is_empty() {
        None
    } else {
        Some(key)
    }
}

pub struct WindowsBleBackend {
    is_peripheral: bool,
    outbound_uuid: String,
    inbound_uuid: String,
    state: Arc<Mutex<WinState>>,
    /// 所有不能阻塞、不能串对端的决策都在这里；三平台可测。
    core: Arc<BackendCore<WinRtTransport>>,
    events: Sender<BlePlatformEvent>,
}

impl WindowsBleBackend {
    pub fn new(
        role: BleRole,
        topology: BleTopology,
        events: Sender<BlePlatformEvent>,
    ) -> Result<Arc<Self>, String> {
        let gatt_role = BleGattRole::for_session(role, topology);
        let is_peripheral = gatt_role == BleGattRole::Peripheral;
        let (outbound_uuid, inbound_uuid) = BleGattRole::characteristic_uuids(role, topology);

        let (radio, initial_state) = match fetch_adapter_radio() {
            Ok(info) => (info.radio, info.state),
            Err(_) => (None, BleAdapterState::Unsupported),
        };

        let state_arc = Arc::new(Mutex::new(WinState {
            shut_down: false,
            radio: None,
            radio_state_token: None,
            service_guid: None,
            provider: None,
            meta_char: None,
            inbound_char: None,
            notify_local: None,
            write_token: None,
            sub_token: None,
            watcher: None,
            watcher_received_token: None,
            watcher_stopped_token: None,
            scanning_uuid: None,
        }));

        let transport = Arc::new(WinRtTransport {
            core: OnceLock::new(),
        });
        let core = Arc::new(BackendCore::new(
            if is_peripheral {
                Role::Peripheral
            } else {
                Role::Central
            },
            Timings::default(),
            transport,
            events.clone(),
            initial_state,
        ));
        // 核心建好之后把它回填给传输层：登记回调、借线程池都要经它。
        let _ = core.transport().core.set(Arc::downgrade(&core));

        let backend = Arc::new(Self {
            is_peripheral,
            outbound_uuid: outbound_uuid.to_owned(),
            inbound_uuid: inbound_uuid.to_owned(),
            state: state_arc,
            core,
            events: events.clone(),
        });

        if let Some(r) = radio {
            let weak_core = Arc::downgrade(&backend.core);
            let token = r.StateChanged(&TypedEventHandler::new(
                move |sender: Ref<'_, Radio>,
                      _args: Ref<'_, IInspectable>|
                      -> windows::core::Result<()> {
                    let Some(radio_ref) = sender.as_ref() else {
                        return Ok(());
                    };
                    let st = map_radio_state(radio_ref.State().unwrap_or(RadioState::Unknown));
                    if let Some(core) = weak_core.upgrade() {
                        core.adapter_state_changed(st);
                    }
                    Ok(())
                },
            ));
            let mut guard = lock_win_state(&backend.state);
            if let Ok(t) = token {
                guard.radio_state_token = Some(t);
            }
            guard.radio = Some(r);
        }

        Ok(backend)
    }

    fn char_uuids_for_service(&self, service_guid: GUID) -> Option<CharUuids> {
        Some(CharUuids {
            service: service_guid,
            meta: parse_guid(CHAR_ROOM_META_UUID).ok()?,
            write: parse_guid(&self.outbound_uuid).ok()?,
            notify: parse_guid(&self.inbound_uuid).ok()?,
        })
    }

    fn cleanup_peripheral_setup_partial(
        provider: Option<&GattServiceProvider>,
        w_token: Option<i64>,
        s_token: Option<i64>,
        in_char: Option<&GattLocalCharacteristic>,
        out_char: Option<&GattLocalCharacteristic>,
    ) {
        if let (Some(ch), Some(t)) = (in_char, w_token) {
            let _ = ch.RemoveWriteRequested(t);
        }
        if let (Some(ch), Some(t)) = (out_char, s_token) {
            let _ = ch.RemoveSubscribedClientsChanged(t);
        }
        if let Some(p) = provider {
            let _ = p.StopAdvertising();
        }
    }
}

impl BlePlatformBackend for WindowsBleBackend {
    fn adapter_state(&self) -> BleAdapterState {
        self.core.adapter_state()
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        // Windows GattServiceProvider cannot forcibly disconnect a single Central; Central can Close() BluetoothLEDevice.
        !self.is_peripheral
    }

    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        if !self.is_peripheral {
            return false;
        }
        let Ok(svc_guid) = parse_guid(service_uuid) else {
            return false;
        };
        let Ok(meta_guid) = parse_guid(CHAR_ROOM_META_UUID) else {
            return false;
        };
        let Ok(in_guid) = parse_guid(&self.inbound_uuid) else {
            return false;
        };
        let Ok(out_guid) = parse_guid(&self.outbound_uuid) else {
            return false;
        };

        let make_adv_params = || -> Result<GattServiceProviderAdvertisingParameters, String> {
            let p = GattServiceProviderAdvertisingParameters::new().map_err(|e| e.to_string())?;
            p.SetIsConnectable(true).map_err(|e| e.to_string())?;
            p.SetIsDiscoverable(true).map_err(|e| e.to_string())?;
            Ok(p)
        };

        // Reuse existing GATT service for the same service UUID so restarting advertisement never
        // destroys active links, characteristics, or subscribed clients.
        if self.core.adapter_state() != BleAdapterState::PoweredOn {
            return false;
        }
        let existing = {
            let guard = lock_win_state(&self.state);
            if guard.shut_down {
                return false;
            }
            if guard.service_guid == Some(svc_guid) {
                match (&guard.provider, &guard.notify_local, &guard.inbound_char) {
                    (Some(p), Some(_), Some(_)) => Some(p.clone()),
                    _ => None,
                }
            } else {
                None
            }
        };
        if let Some(provider) = existing {
            let res = make_adv_params().and_then(|params| {
                let status = provider.AdvertisementStatus().ok();
                let started = matches!(
                    status,
                    Some(GattServiceProviderAdvertisementStatus::Started)
                        | Some(GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData)
                );
                if started {
                    provider.UpdateAdvertisingParameters(&params)
                } else {
                    provider.StartAdvertisingWithParameters(&params)
                }
                .map_err(|e| e.to_string())
            });
            return match res {
                Ok(()) => true,
                Err(e) => {
                    let _ = self.events.send(BlePlatformEvent::Log(format!(
                        "Windows StartAdvertising (reuse provider) failed: {e}"
                    )));
                    false
                }
            };
        }

        let mut in_char_partial: Option<GattLocalCharacteristic> = None;
        let mut out_char_partial: Option<GattLocalCharacteristic> = None;
        let mut w_token_partial: Option<i64> = None;
        let mut s_token_partial: Option<i64> = None;
        let mut provider_partial: Option<GattServiceProvider> = None;

        let setup: Result<
            (
                GattServiceProvider,
                GattLocalCharacteristic,
                GattLocalCharacteristic,
                GattLocalCharacteristic,
                i64,
                i64,
            ),
            String,
        > = (|| {
            let meta_buf = buffer_from_slice(meta_bytes)?;
            let create_op = GattServiceProvider::CreateAsync(svc_guid)
                .map_err(|e| format!("GattServiceProvider::CreateAsync start failed: {e}"))?;
            let create_res = wait_op!(create_op, GATT_SETUP_TIMEOUT)
                .map_err(|e| format!("GattServiceProvider::CreateAsync failed: {e}"))?;
            if create_res.Error().ok() != Some(BluetoothError::Success) {
                return Err(format!(
                    "CreateAsync BluetoothError={:?}",
                    create_res.Error().ok()
                ));
            }
            let provider = create_res
                .ServiceProvider()
                .map_err(|e| format!("CreateAsync ServiceProvider failed: {e}"))?;
            provider_partial = Some(provider.clone());
            let service = provider.Service().map_err(|e| e.to_string())?;

            // RoomMeta Read characteristic (static value served directly by WinRT GATT server).
            let meta_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            meta_params
                .SetCharacteristicProperties(GattCharacteristicProperties::Read)
                .map_err(|e| e.to_string())?;
            meta_params
                .SetReadProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            meta_params
                .SetStaticValue(&meta_buf)
                .map_err(|e| e.to_string())?;
            let m_op = service
                .CreateCharacteristicAsync(meta_guid, &meta_params)
                .map_err(|e| format!("CreateCharacteristicAsync(RoomMeta) start failed: {e}"))?;
            let meta_res = wait_op!(m_op, GATT_SETUP_TIMEOUT)
                .map_err(|e| format!("CreateCharacteristicAsync(RoomMeta) failed: {e}"))?;
            if meta_res.Error().ok() != Some(BluetoothError::Success) {
                return Err(format!(
                    "CreateCharacteristicAsync(RoomMeta) error={:?}",
                    meta_res.Error().ok()
                ));
            }
            let meta_char = meta_res.Characteristic().map_err(|e| e.to_string())?;

            // Inbound Write characteristic.
            let in_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            in_params
                .SetCharacteristicProperties(
                    GattCharacteristicProperties::Write
                        | GattCharacteristicProperties::WriteWithoutResponse,
                )
                .map_err(|e| e.to_string())?;
            in_params
                .SetWriteProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            let in_op = service
                .CreateCharacteristicAsync(in_guid, &in_params)
                .map_err(|e| format!("CreateCharacteristicAsync(inbound) start failed: {e}"))?;
            let in_res = wait_op!(in_op, GATT_SETUP_TIMEOUT)
                .map_err(|e| format!("CreateCharacteristicAsync(inbound) failed: {e}"))?;
            if in_res.Error().ok() != Some(BluetoothError::Success) {
                return Err(format!(
                    "CreateCharacteristicAsync(inbound) error={:?}",
                    in_res.Error().ok()
                ));
            }
            let in_char = in_res.Characteristic().map_err(|e| e.to_string())?;
            in_char_partial = Some(in_char.clone());

            let weak_core = Arc::downgrade(&self.core);
            let w_token = in_char
                .WriteRequested(&TypedEventHandler::new(
                    move |_sender: Ref<'_, GattLocalCharacteristic>,
                          args: Ref<'_, GattWriteRequestedEventArgs>|
                          -> windows::core::Result<()> {
                        let Some(a) = args.as_ref() else { return Ok(()); };
                        // Hold a WinRT deferral so GetRequestAsync + Respond complete before server timeout.
                        let _deferral = DeferralGuard(a.GetDeferral().ok());
                        let dev_key = a.Session().ok().and_then(|s| session_device_key(&s));

                        let Ok(op) = a.GetRequestAsync() else { return Ok(()); };
                        let req: GattWriteRequest = match wait_op!(op, WRITE_REQUEST_TIMEOUT) {
                            Ok(r) => r,
                            Err(_) => return Ok(()),
                        };
                        let is_with_response =
                            req.Option().ok() == Some(GattWriteOption::WriteWithResponse);
                        let offset_ok = req.Offset().ok() == Some(0);
                        let bytes_opt = if offset_ok {
                            req.Value().ok().and_then(|b| slice_from_buffer(&b).ok())
                        } else {
                            None
                        };

                        // 身份认不出、后端已停机、或这个客户端被本地撤销过：一律不收（fail-closed）。
                        let mut accepted = false;
                        if let (Some(key), Some(bytes)) = (dev_key, bytes_opt) {
                            if let Some(core) = weak_core.upgrade() {
                                accepted = core.deliver_inbound(&key, bytes);
                            }
                        }

                        if is_with_response {
                            if accepted {
                                let _ = req.Respond();
                            } else if let Ok(code) = GattProtocolError::InvalidPdu() {
                                let _ = req.RespondWithProtocolError(code);
                            } else {
                                let _ = req.Respond();
                            }
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| format!("WriteRequested register failed: {e}"))?;
            w_token_partial = Some(w_token);

            // Outbound Notify characteristic (strict per-client unicast).
            let out_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            out_params
                .SetCharacteristicProperties(GattCharacteristicProperties::Notify)
                .map_err(|e| e.to_string())?;
            out_params
                .SetReadProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            let out_op = service
                .CreateCharacteristicAsync(out_guid, &out_params)
                .map_err(|e| format!("CreateCharacteristicAsync(outbound) start failed: {e}"))?;
            let out_res = wait_op!(out_op, GATT_SETUP_TIMEOUT)
                .map_err(|e| format!("CreateCharacteristicAsync(outbound) failed: {e}"))?;
            if out_res.Error().ok() != Some(BluetoothError::Success) {
                return Err(format!(
                    "CreateCharacteristicAsync(outbound) error={:?}",
                    out_res.Error().ok()
                ));
            }
            let out_char = out_res.Characteristic().map_err(|e| e.to_string())?;
            out_char_partial = Some(out_char.clone());

            let weak_core = Arc::downgrade(&self.core);
            let s_token = out_char
                .SubscribedClientsChanged(&TypedEventHandler::new(
                    move |sender: Ref<'_, GattLocalCharacteristic>,
                          _args: Ref<'_, IInspectable>|
                          -> windows::core::Result<()> {
                        let Some(ch) = sender.as_ref() else { return Ok(()); };
                        let Ok(list) = ch.SubscribedClients() else { return Ok(()); };
                        // 只把「谁在场 + 它的句柄 + MTU」报给核心；连上 / 离开的判定与事件都在那边。
                        let mut present: Vec<SubscribedClientInfo<WinNotifyTarget>> = Vec::new();
                        for client in &list {
                            let Some(session) = client.Session().ok() else { continue; };
                            let Some(key) = session_device_key(&session) else { continue; };
                            let mtu = client_mtu_payload(&client, &session);
                            present.push(SubscribedClientInfo {
                                key,
                                target: WinNotifyTarget {
                                    char: ch.clone(),
                                    client,
                                },
                                mtu_payload: mtu,
                            });
                        }
                        if let Some(core) = weak_core.upgrade() {
                            core.on_subscriptions_changed(present);
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| format!("SubscribedClientsChanged register failed: {e}"))?;
            s_token_partial = Some(s_token);

            let adv_params = make_adv_params()?;
            provider
                .StartAdvertisingWithParameters(&adv_params)
                .map_err(|e| format!("StartAdvertisingWithParameters failed: {e}"))?;

            Ok((provider, meta_char, in_char, out_char, w_token, s_token))
        })();

        match setup {
            Ok((provider, meta_char, in_char, out_char, w_token, s_token)) => {
                let old_cleanup = {
                    let mut guard = lock_win_state(&self.state);
                    if guard.shut_down {
                        None
                    } else {
                        let old = (
                            guard.provider.take(),
                            guard.inbound_char.take(),
                            guard.notify_local.take(),
                            guard.write_token.take(),
                            guard.sub_token.take(),
                        );
                        guard.service_guid = Some(svc_guid);
                        guard.provider = Some(provider.clone());
                        guard.meta_char = Some(meta_char);
                        guard.inbound_char = Some(in_char.clone());
                        guard.notify_local = Some(out_char.clone());
                        guard.write_token = Some(w_token);
                        guard.sub_token = Some(s_token);
                        Some(old)
                    }
                };
                if let Some((old_p, old_in, old_out, old_wt, old_st)) = old_cleanup {
                    if let (Some(ch), Some(t)) = (old_in, old_wt) {
                        let _ = ch.RemoveWriteRequested(t);
                    }
                    if let (Some(ch), Some(t)) = (old_out, old_st) {
                        let _ = ch.RemoveSubscribedClientsChanged(t);
                    }
                    if let Some(p) = old_p {
                        let _ = p.StopAdvertising();
                    }
                    true
                } else {
                    Self::cleanup_peripheral_setup_partial(
                        Some(&provider),
                        Some(w_token),
                        Some(s_token),
                        Some(&in_char),
                        Some(&out_char),
                    );
                    false
                }
            }
            Err(e) => {
                Self::cleanup_peripheral_setup_partial(
                    provider_partial.as_ref(),
                    w_token_partial,
                    s_token_partial,
                    in_char_partial.as_ref(),
                    out_char_partial.as_ref(),
                );
                let _ = self
                    .events
                    .send(BlePlatformEvent::Log(format!("Windows StartAdvertising failed: {e}")));
                false
            }
        }
    }

    fn stop_advertising(&self) {
        let provider = {
            let guard = lock_win_state(&self.state);
            guard.provider.clone()
        };
        // Stop BLE advertisement only; keep GattServiceProvider & subscribed clients alive
        // for active links (essential for Direction B after host connects).
        if let Some(p) = provider {
            let _ = p.StopAdvertising();
        }
    }

    fn start_scanning(&self, service_uuid: &str) -> bool {
        if self.is_peripheral {
            return false;
        }
        let Ok(target_guid) = parse_guid(service_uuid) else {
            return false;
        };
        let Some(uuids) = self.char_uuids_for_service(target_guid) else {
            return false;
        };
        if self.adapter_state() != BleAdapterState::PoweredOn {
            let _ = self.events.send(BlePlatformEvent::Log(
                "Windows StartScanning failed: Bluetooth adapter not powered on".to_owned(),
            ));
            return false;
        }

        // 先让核心换代（旧扫描的在途发现结果从此作废），再停旧 watcher、起新的。
        self.stop_scanning();
        let Some(scan_gen) = self.core.start_scan(target_guid.to_u128()) else {
            return false;
        };

        let setup: Result<(BluetoothLEAdvertisementWatcher, i64, i64), String> = (|| {
            let watcher = BluetoothLEAdvertisementWatcher::new().map_err(|e| e.to_string())?;
            watcher
                .SetScanningMode(BluetoothLEScanningMode::Active)
                .map_err(|e| e.to_string())?;
            let filter = watcher.AdvertisementFilter().map_err(|e| e.to_string())?;
            let adv = filter.Advertisement().map_err(|e| e.to_string())?;
            adv.ServiceUuids()
                .map_err(|e| e.to_string())?
                .Append(target_guid)
                .map_err(|e| e.to_string())?;

            let weak_core = Arc::downgrade(&self.core);
            let weak_state = Arc::downgrade(&self.state);
            let service_id: ServiceId = target_guid.to_u128();
            let r_token = watcher
                .Received(&TypedEventHandler::new(
                    move |_w: Ref<'_, BluetoothLEAdvertisementWatcher>,
                          args: Ref<'_, BluetoothLEAdvertisementReceivedEventArgs>|
                          -> windows::core::Result<()> {
                        let Some(a) = args.as_ref() else { return Ok(()); };
                        let Ok(addr) = a.BluetoothAddress() else { return Ok(()) };
                        if addr == 0 {
                            return Ok(());
                        }
                        let addr_type = a
                            .BluetoothAddressType()
                            .unwrap_or(BluetoothAddressType::Unspecified);
                        let rssi = a.RawSignalStrengthInDBm().ok();
                        let (Some(core), Some(state)) = (weak_core.upgrade(), weak_state.upgrade()) else {
                            return Ok(());
                        };
                        if lock_win_state(&state).shut_down {
                            return Ok(());
                        }
                        // 认领、限速、读元数据、上报全在核心里，带着这个 watcher 的代次；
                        // 旧 watcher 的迟到回调对不上代次，污染不了新扫描。这里绝不等待。
                        core.discover(
                            scan_gen,
                            addr,
                            rssi,
                            service_id,
                            WinTarget {
                                addr,
                                addr_type,
                                uuids,
                            },
                        );
                        Ok(())
                    },
                ))
                .map_err(|e| format!("Received register failed: {e}"))?;

            let ev_stop = self.events.clone();
            let s_token = watcher
                .Stopped(&TypedEventHandler::new(
                    move |_w: Ref<'_, BluetoothLEAdvertisementWatcher>,
                          args: Ref<'_, BluetoothLEAdvertisementWatcherStoppedEventArgs>|
                          -> windows::core::Result<()> {
                        let err = args.as_ref().and_then(|a| a.Error().ok());
                        if err.is_some() && err != Some(BluetoothError::Success) {
                            let _ = ev_stop.send(BlePlatformEvent::Log(format!(
                                "Windows BluetoothLEAdvertisementWatcher stopped with BluetoothError={err:?}"
                            )));
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| format!("Stopped register failed: {e}"))?;

            watcher.Start().map_err(|e| format!("watcher.Start failed: {e}"))?;
            Ok((watcher, r_token, s_token))
        })();

        match setup {
            Ok((watcher, r_token, s_token)) => {
                let mut guard = lock_win_state(&self.state);
                if guard.shut_down {
                    drop(guard);
                    retire_watcher(Some(watcher), Some(r_token), Some(s_token));
                    self.core.stop_scan();
                    return false;
                }
                guard.watcher = Some(watcher);
                guard.watcher_received_token = Some(r_token);
                guard.watcher_stopped_token = Some(s_token);
                guard.scanning_uuid = Some(target_guid);
                true
            }
            Err(e) => {
                // 没起来的扫描不能留着一个活的代次：上面换的代次就此作废（旧发现结果照样
                // 不会回流），但不再认领任何广告。
                self.core.stop_scan();
                let _ = self
                    .events
                    .send(BlePlatformEvent::Log(format!("Windows StartScanning failed: {e}")));
                false
            }
        }
    }

    fn stop_scanning(&self) {
        // 先让核心把这一代扫描作废（在途的发现结果回来时直接丢弃），再停 watcher。
        // 地址簿留在核心里：停扫之后对刚发现的对端 open_link 照样能建链。
        self.core.stop_scan();
        let retired = {
            let mut guard = lock_win_state(&self.state);
            guard.scanning_uuid = None;
            (
                guard.watcher.take(),
                guard.watcher_received_token.take(),
                guard.watcher_stopped_token.take(),
            )
        };
        retire_watcher(retired.0, retired.1, retired.2);
    }

    fn open_link(&self, peer_id: u64) -> bool {
        // #551：只登记「开始建链」就返回；解析 GATT、订阅 CCCD 在链路线程池上跑，
        // 结束时恰好发一条 PeerConnected 或 PeerDisconnected。调用线程（可能在 FFI 锁内）不等。
        self.core.open_link(peer_id)
    }

    fn close_link(&self, peer_id: u64) {
        if self.is_peripheral {
            self.core.close_client(peer_id);
            return;
        }
        // 取消进行中的建链，或摘掉已打开的链路；句柄的收尾由核心交给传输层丢到线程池上，
        // 所以带等待的 CCCD 清除也不在调用线程上做。
        self.core
            .tear_link(peer_id, None, "Closed by local close_link request");
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        // #549 / #550：两种角色的在途登记都在核心里，平台写永远在线程池的工作线程上等。
        self.core.write_fragment(peer_id, fragment)
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        if self.is_peripheral {
            self.core.client_mtu(peer_id).unwrap_or(20)
        } else {
            self.core.link_mtu(peer_id).unwrap_or(20)
        }
    }

    fn shutdown(&self) {
        // 先让核心关门：此后所有迟到回调（在途写完成、建链完成、订阅变化、射频事件）一律作废，
        // 已打开链路的句柄同步交还（不再清 CCCD）。
        self.core.shutdown();
        self.stop_scanning();

        let (radio, radio_token, provider, in_char, out_char, w_token, s_token) = {
            let mut guard = lock_win_state(&self.state);
            if guard.shut_down {
                return;
            }
            guard.shut_down = true;
            guard.service_guid = None;
            guard.meta_char = None;
            (
                guard.radio.take(),
                guard.radio_state_token.take(),
                guard.provider.take(),
                guard.inbound_char.take(),
                guard.notify_local.take(),
                guard.write_token.take(),
                guard.sub_token.take(),
            )
        };

        if let (Some(r), Some(t)) = (radio, radio_token) {
            let _ = r.RemoveStateChanged(t);
        }
        if let (Some(ch), Some(t)) = (in_char, w_token) {
            let _ = ch.RemoveWriteRequested(t);
        }
        if let (Some(ch), Some(t)) = (out_char, s_token) {
            let _ = ch.RemoveSubscribedClientsChanged(t);
        }
        if let Some(p) = provider {
            let _ = p.StopAdvertising();
        }
    }
}

impl Drop for WindowsBleBackend {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn parse_guid_handles_formats_and_rejects_garbage_without_panic() {
        let expected = GUID::try_from(CHAR_ROOM_META_UUID).unwrap();
        assert_eq!(parse_guid(CHAR_ROOM_META_UUID).unwrap(), expected);
        assert_eq!(
            parse_guid(&CHAR_ROOM_META_UUID.to_ascii_uppercase()).unwrap(),
            expected
        );
        assert_eq!(
            parse_guid(&format!("{{{CHAR_ROOM_META_UUID}}}")).unwrap(),
            expected
        );
        let compact: String = CHAR_ROOM_META_UUID.chars().filter(|c| *c != '-').collect();
        assert_eq!(parse_guid(&compact).unwrap(), expected);

        for bad in [
            "",
            "short",
            "0747efea4b1954f9b3ab2bb920583bd",
            "0747efea-4b19-54f9-b3ab-2bb920583bdg",
            "0747efea4b19-54f9b3ab2bb920583bd7extra",
            "éééééééééééééééé",
            "中文测试中文测试中文测试中文测试",
        ] {
            assert!(parse_guid(bad).is_err(), "should reject {bad:?}");
        }
    }

    #[test]
    fn buffer_roundtrip_preserves_arbitrary_bytes() {
        for len in [0usize, 1, 20, 244, 512] {
            let data: Vec<u8> = (0..len).map(|i| (i % 251) as u8).collect();
            let buf = buffer_from_slice(&data).expect("buffer_from_slice");
            assert_eq!(slice_from_buffer(&buf).unwrap(), data);
        }
    }

    #[test]
    fn wait_future_completes_on_wake_and_times_out_with_cancel() {
        let ready = wait_future(
            async { Ok::<u32, windows::core::Error>(42u32) },
            Duration::from_secs(1),
            || panic!("ready future must not cancel"),
        )
        .unwrap();
        assert_eq!(ready, 42);

        struct DelayedFuture {
            waker_slot: Arc<Mutex<Option<Waker>>>,
            done: Arc<AtomicBool>,
        }
        impl std::future::Future for DelayedFuture {
            type Output = windows::core::Result<u32>;
            fn poll(
                self: std::pin::Pin<&mut Self>,
                cx: &mut Context<'_>,
            ) -> Poll<Self::Output> {
                if self.done.load(Ordering::SeqCst) {
                    Poll::Ready(Ok(7))
                } else {
                    *self.waker_slot.lock().unwrap() = Some(cx.waker().clone());
                    Poll::Pending
                }
            }
        }
        let waker_slot: Arc<Mutex<Option<Waker>>> = Arc::new(Mutex::new(None));
        let done = Arc::new(AtomicBool::new(false));
        let (ws_c, done_c) = (Arc::clone(&waker_slot), Arc::clone(&done));
        let helper = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            done_c.store(true, Ordering::SeqCst);
            if let Some(w) = ws_c.lock().unwrap().take() {
                w.wake();
            }
        });
        let fut = DelayedFuture {
            waker_slot,
            done,
        };
        let val = wait_future(fut, Duration::from_secs(2), || {
            panic!("must not cancel completing future")
        })
        .unwrap();
        helper.join().unwrap();
        assert_eq!(val, 7);

        let cancelled = Arc::new(AtomicBool::new(false));
        let c2 = Arc::clone(&cancelled);
        let start = Instant::now();
        let timed_out = wait_future(
            std::future::pending::<windows::core::Result<u32>>(),
            Duration::from_millis(40),
            move || {
                c2.store(true, Ordering::SeqCst);
            },
        );
        assert!(timed_out.is_err());
        assert!(cancelled.load(Ordering::SeqCst));
        assert!(start.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn peripheral_roles_and_characteristic_directions_cover_both_topologies() {
        for topo in [BleTopology::HostPeripheral, BleTopology::HostCentral] {
            let host_role = BleGattRole::for_session(BleRole::Host, topo);
            let client_role = BleGattRole::for_session(BleRole::Client, topo);
            assert_ne!(host_role, client_role);
        }
        // (Host, HostPeripheral) and (Client, HostCentral) are Peripheral; the other two are Central.
        assert!(WindowsBleBackend::new(
            BleRole::Host,
            BleTopology::HostPeripheral,
            mpsc::channel().0,
        )
        .unwrap()
        .is_peripheral);
        assert!(!WindowsBleBackend::new(
            BleRole::Host,
            BleTopology::HostCentral,
            mpsc::channel().0,
        )
        .unwrap()
        .is_peripheral);
    }

    #[test]
    fn windows_backend_offline_guards_without_radio_interaction() {
        let (tx, _rx) = mpsc::channel();
        let central = WindowsBleBackend::new(BleRole::Host, BleTopology::HostCentral, tx.clone()).unwrap();
        assert!(central.can_actively_disconnect_peer());
        assert!(!central.start_advertising(CHAR_ROOM_META_UUID, &[1, 2, 3]));
        assert!(!central.start_scanning("not-a-uuid"));
        assert!(!central.open_link(99999));
        assert_eq!(central.write_fragment(99999, &[1, 2, 3]), BleWriteResult::Unavailable);
        assert_eq!(central.negotiated_mtu_payload(99999), 20);
        central.stop_scanning();
        central.stop_advertising();
        central.close_link(99999);

        let periph = WindowsBleBackend::new(BleRole::Host, BleTopology::HostPeripheral, tx).unwrap();
        assert!(!periph.can_actively_disconnect_peer());
        assert!(!periph.start_advertising("bad-uuid", &[1, 2, 3]));
        assert!(!periph.start_scanning(CHAR_ROOM_META_UUID));
        assert!(!periph.open_link(99999));
        assert_eq!(periph.write_fragment(99999, &[1]), BleWriteResult::Unavailable);
        periph.close_link(99999);
        periph.shutdown();
        periph.shutdown();
        periph.stop_advertising();
        central.shutdown();
        central.shutdown();
    }
}
