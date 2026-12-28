//! Windows WinRT `Windows.Devices.Bluetooth` backend (MIT OR Apache-2.0 via `windows` 0.62).
//!
//! Works in unpackaged Win32 desktop processes (no MSIX/Store manifest required):
//! - Probes `BluetoothAdapter::GetDefaultAsync` (`IsLowEnergySupported`, `IsPeripheralRoleSupported`)
//!   and `Radio::State`, and tracks `Radio::StateChanged` for runtime power transitions.
//! - Central mode: `BluetoothLEAdvertisementWatcher` (128-bit Service UUID) + `BluetoothLEDevice`
//!   + `GattSession::MaxPduSize` + `WriteValueWithResultAndOptionAsync` (`WriteWithResponse`) +
//!   `ValueChanged`. GATT discovery runs on worker threads so WinRT `Received` callbacks stay non-blocking.
//! - Peripheral mode: `GattServiceProvider` + `GattLocalCharacteristic` + strict 2-argument unicast
//!   `NotifyValueForSubscribedClientAsync(buf, client)`. `stop_advertising` only stops advertisement
//!   and never tears down the live GATT service or subscribed clients.
//!
//! This file is only the WinRT adapter. Everything that decides *when* a fragment is sent, which peer a
//! completion belongs to, or what a late callback means lives in `super::win_core`, where it runs on
//! every platform under offline tests. Here, a platform write is started and awaited on a worker thread
//! (`Transport::notify` / `Transport::write`); the caller's thread never waits on WinRT (#549 / #550).

use super::win_core::backend::{BackendCore, Role, SubscribedClientInfo};
use super::win_core::send::{SendFailure, SendOutcome};
use super::win_core::backend::Transport;
use crate::{
    clamp_att_mtu_to_payload, clamp_payload_limit, BleAdapterState, BleGattRole, BlePlatformBackend,
    BlePlatformEvent, BleProbeReport, BleRole, BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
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
const CENTRAL_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const CENTRAL_GATT_TIMEOUT: Duration = Duration::from_secs(8);
const CHAR_DISCOVER_TIMEOUT: Duration = Duration::from_secs(6);
const GATT_READ_TIMEOUT: Duration = Duration::from_secs(5);
const CCCD_TIMEOUT: Duration = Duration::from_secs(5);
const CENTRAL_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const UNSUBSCRIBE_TIMEOUT: Duration = Duration::from_secs(2);
const DISCOVERY_RETRY_INTERVAL: Duration = Duration::from_secs(2);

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

/// `win_core::Transport` 的 WinRT 实现。这里的每个方法都会阻塞到完成或超时，
/// 所以只允许在线程池的工作线程上调用。
struct WinRtTransport;

impl Transport for WinRtTransport {
    type NotifyTarget = WinNotifyTarget;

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
}

struct WinCentralPeer {
    addr: u64,
    link_gen: u64,
    device: BluetoothLEDevice,
    session: Option<GattSession>,
    write_char: GattCharacteristic,
    notify_char: GattCharacteristic,
    mtu_payload: i32,
    notify_token: Option<i64>,
    conn_token: Option<i64>,
    in_flight_write: bool,
    link_open: bool,
}

/// 只放 WinRT 句柄与 Central 侧的同步簿记。适配器状态、Peripheral 的订阅花名册、每对端的发送
/// 门闩都在 `BackendCore` 里（那边三平台可测），这里不重复存。
struct WinState {
    shut_down: bool,
    /// Central 侧发现的对端编号；Peripheral 侧的编号在核心的花名册里。
    next_peer_id: u64,
    next_link_gen: u64,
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
    // Central client state.
    watcher: Option<BluetoothLEAdvertisementWatcher>,
    watcher_received_token: Option<i64>,
    watcher_stopped_token: Option<i64>,
    scanning_uuid: Option<GUID>,
    target_service_guid: Option<GUID>,
    central_peers: HashMap<u64, WinCentralPeer>,
    addr_to_peer: HashMap<u64, u64>,
    peer_to_addr: HashMap<u64, u64>,
    addr_types: HashMap<u64, BluetoothAddressType>,
    in_flight_discoveries: HashSet<u64>,
    discovered_meta_addrs: HashSet<u64>,
    last_discovery_attempt: HashMap<u64, Instant>,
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

fn cleanup_central_peer_handles(peer: &WinCentralPeer) {
    if let Some(t) = peer.notify_token {
        let _ = peer.notify_char.RemoveValueChanged(t);
    }
    if let Some(t) = peer.conn_token {
        let _ = peer.device.RemoveConnectionStatusChanged(t);
    }
    if let Some(s) = &peer.session {
        let _ = s.SetMaintainConnection(false);
        let _ = s.Close();
    }
    let _ = peer.device.Close();
}

fn remove_central_peer(
    state: &Mutex<WinState>,
    events: &Sender<BlePlatformEvent>,
    peer_id: u64,
    expected_gen: Option<u64>,
    reason: &str,
    emit_event: bool,
) {
    let removed = {
        let mut guard = lock_win_state(state);
        if guard.shut_down {
            return;
        }
        if let Some(gen) = expected_gen {
            if guard.central_peers.get(&peer_id).map(|p| p.link_gen) != Some(gen) {
                return;
            }
        }
        let Some(mut p) = guard.central_peers.remove(&peer_id) else {
            return;
        };
        let should_emit = emit_event && p.link_open;
        p.link_open = false;
        p.in_flight_write = false;
        guard.discovered_meta_addrs.remove(&p.addr);
        if should_emit {
            let _ = events.send(BlePlatformEvent::PeerDisconnected {
                peer_id,
                reason: reason.to_owned(),
            });
        }
        p
    };
    cleanup_central_peer_handles(&removed);
}

struct CentralWriteJob {
    peer_id: u64,
    link_gen: u64,
    write_char: GattCharacteristic,
    bytes: Vec<u8>,
}

fn run_write_worker_loop(
    weak_state: Weak<Mutex<WinState>>,
    events: Sender<BlePlatformEvent>,
    rx: mpsc::Receiver<CentralWriteJob>,
) {
    while let Ok(job) = rx.recv() {
        let should_run = weak_state
            .upgrade()
            .map(|st| {
                let guard = lock_win_state(&st);
                !guard.shut_down
                    && guard
                        .central_peers
                        .get(&job.peer_id)
                        .map(|p| p.link_open && p.link_gen == job.link_gen)
                        .unwrap_or(false)
            })
            .unwrap_or(false);
        if !should_run {
            continue;
        }

        let Ok(buf) = buffer_from_slice(&job.bytes) else {
            if let Some(st_arc) = weak_state.upgrade() {
                if let Some(p) = lock_win_state(&st_arc).central_peers.get_mut(&job.peer_id) {
                    if p.link_gen == job.link_gen {
                        p.in_flight_write = false;
                    }
                }
            }
            continue;
        };
        let res = job
            .write_char
            .WriteValueWithResultAndOptionAsync(&buf, GattWriteOption::WriteWithResponse);
        let outcome = match res {
            Ok(op) => wait_op!(op, CENTRAL_WRITE_TIMEOUT)
                .map_err(|e| e.to_string())
                .map(|r| r.Status().ok()),
            Err(e) => Err(e.to_string()),
        };
        match outcome {
            Ok(Some(st)) if st == GattCommunicationStatus::Success => {
                if let Some(st_arc) = weak_state.upgrade() {
                    let mut guard = lock_win_state(&st_arc);
                    if guard.shut_down {
                        continue;
                    }
                    if let Some(p) = guard.central_peers.get_mut(&job.peer_id) {
                        if p.link_gen == job.link_gen {
                            p.in_flight_write = false;
                            if p.link_open {
                                let _ = events.send(BlePlatformEvent::ReadyToWrite {
                                    peer_id: job.peer_id,
                                });
                            }
                        }
                    }
                }
            }
            other => {
                let detail = match other {
                    Ok(Some(s)) => format!("status={s:?}"),
                    Ok(None) => "status read failed".to_owned(),
                    Err(e) => e.to_string(),
                };
                if let Some(st_arc) = weak_state.upgrade() {
                    remove_central_peer(
                        &st_arc,
                        &events,
                        job.peer_id,
                        Some(job.link_gen),
                        &format!("WinRT Central WriteValue failed ({detail})"),
                        true,
                    );
                }
            }
        }
    }
}

#[derive(Clone, Copy)]
struct CharUuids {
    service: GUID,
    meta: GUID,
    write: GUID,
    notify: GUID,
}

struct ResolvedCentral {
    device: BluetoothLEDevice,
    session: Option<GattSession>,
    write_char: GattCharacteristic,
    notify_char: GattCharacteristic,
    mtu_payload: i32,
    meta_bytes: Vec<u8>,
}

fn find_remote_char(svc: &GattDeviceService, uuid: GUID) -> Result<GattCharacteristic, String> {
    let op = svc
        .GetCharacteristicsForUuidWithCacheModeAsync(uuid, BluetoothCacheMode::Uncached)
        .map_err(|e| format!("GetCharacteristicsForUuid start failed: {e}"))?;
    let res = wait_op!(op, CHAR_DISCOVER_TIMEOUT)
        .map_err(|e| format!("GetCharacteristicsForUuid failed: {e}"))?;
    if res.Status().ok() != Some(GattCommunicationStatus::Success) {
        return Err(format!(
            "GetCharacteristicsForUuid status={:?}",
            res.Status().ok()
        ));
    }
    let list = res.Characteristics().map_err(|e| e.to_string())?;
    for ch in &list {
        if ch.Uuid().ok() == Some(uuid) {
            return Ok(ch);
        }
    }
    Err("expected characteristic UUID not present".to_owned())
}

fn resolve_central_gatt(
    addr: u64,
    addr_type: BluetoothAddressType,
    uuids: CharUuids,
) -> Result<ResolvedCentral, String> {
    let dev = if addr_type == BluetoothAddressType::Public || addr_type == BluetoothAddressType::Random {
        let op = BluetoothLEDevice::FromBluetoothAddressWithBluetoothAddressTypeAsync(addr, addr_type)
            .map_err(|e| format!("FromBluetoothAddressWithType start failed: {e}"))?;
        wait_op!(op, CENTRAL_CONNECT_TIMEOUT)
    } else {
        let op = BluetoothLEDevice::FromBluetoothAddressAsync(addr)
            .map_err(|e| format!("FromBluetoothAddressAsync start failed: {e}"))?;
        wait_op!(op, CENTRAL_CONNECT_TIMEOUT)
    }
    .map_err(|e| format!("FromBluetoothAddressAsync failed: {e}"))?;

    let inner = (|| {
        let op = dev
            .GetGattServicesForUuidWithCacheModeAsync(uuids.service, BluetoothCacheMode::Uncached)
            .map_err(|e| format!("GetGattServicesForUuid start failed: {e}"))?;
        let svcs = wait_op!(op, CENTRAL_GATT_TIMEOUT)
            .map_err(|e| format!("GetGattServicesForUuid failed: {e}"))?;
        if svcs.Status().ok() != Some(GattCommunicationStatus::Success) {
            return Err(format!(
                "GetGattServicesForUuid status={:?}",
                svcs.Status().ok()
            ));
        }
        let mut found_svc = None;
        for s in &svcs.Services().map_err(|e| e.to_string())? {
            if s.Uuid().ok() == Some(uuids.service) {
                found_svc = Some(s);
                break;
            }
        }
        let svc = found_svc.ok_or_else(|| "service UUID not found on remote device".to_owned())?;

        let meta_c = find_remote_char(&svc, uuids.meta)?;
        let write_c = find_remote_char(&svc, uuids.write)?;
        let notify_c = find_remote_char(&svc, uuids.notify)?;

        let rop = meta_c
            .ReadValueWithCacheModeAsync(BluetoothCacheMode::Uncached)
            .map_err(|e| format!("ReadValue(RoomMeta) start failed: {e}"))?;
        let read_res = wait_op!(rop, GATT_READ_TIMEOUT)
            .map_err(|e| format!("ReadValue(RoomMeta) failed: {e}"))?;
        if read_res.Status().ok() != Some(GattCommunicationStatus::Success) {
            return Err(format!(
                "ReadValue(RoomMeta) status={:?}",
                read_res.Status().ok()
            ));
        }
        let meta_buf = read_res.Value().map_err(|e| e.to_string())?;
        let meta_bytes = slice_from_buffer(&meta_buf)?;

        let session = svc.Session().ok().or_else(|| {
            let bt_dev_id = dev.BluetoothDeviceId().ok()?;
            let s_op = GattSession::FromDeviceIdAsync(&bt_dev_id).ok()?;
            wait_op!(s_op, CENTRAL_CONNECT_TIMEOUT).ok()
        });
        if let Some(s) = &session {
            // Keep the BLE link alive across idle gaps for the lifetime of the open link.
            let _ = s.SetMaintainConnection(true);
        }
        let mtu_payload = central_mtu_payload(&session, 20);
        Ok(ResolvedCentral {
            device: dev.clone(),
            session,
            write_char: write_c,
            notify_char: notify_c,
            mtu_payload,
            meta_bytes,
        })
    })();

    if inner.is_err() {
        let _ = dev.Close();
    }
    inner
}

fn run_central_discovery_worker(
    weak_state: Weak<Mutex<WinState>>,
    events: Sender<BlePlatformEvent>,
    addr: u64,
    addr_type: BluetoothAddressType,
    peer_id: u64,
    uuids: CharUuids,
    rssi: Option<i16>,
) {
    match resolve_central_gatt(addr, addr_type, uuids) {
        Ok(res) => {
            let meta_for_event = res.meta_bytes.clone();
            let old_to_cleanup = {
            let Some(st_arc) = weak_state.upgrade() else {
                return;
            };
            let mut guard = lock_win_state(&st_arc);
            guard.in_flight_discoveries.remove(&addr);
            if guard.shut_down {
                return;
            }
            if guard
                .central_peers
                .get(&peer_id)
                .map(|p| p.link_open)
                .unwrap_or(false)
            {
                return;
            }
            let emit_meta =
                guard.scanning_uuid.is_some() && !guard.discovered_meta_addrs.contains(&addr);
            guard.discovered_meta_addrs.insert(addr);
            let new_peer = WinCentralPeer {
                addr,
                link_gen: 0,
                device: res.device,
                session: res.session,
                write_char: res.write_char,
                notify_char: res.notify_char,
                mtu_payload: res.mtu_payload,
                notify_token: None,
                conn_token: None,
                in_flight_write: false,
                link_open: false,
            };
            let old = guard.central_peers.insert(peer_id, new_peer);
            if emit_meta {
                let _ = events.send(BlePlatformEvent::PeerDiscovered {
                    peer_id,
                    meta_bytes: meta_for_event,
                    rssi,
                });
            }
            old
        };
        if let Some(old) = old_to_cleanup {
            cleanup_central_peer_handles(&old);
        }
        }
        Err(err) => {
            let alive = weak_state
                .upgrade()
                .map(|st| {
                    let mut guard = lock_win_state(&st);
                    guard.in_flight_discoveries.remove(&addr);
                    !guard.shut_down
                })
                .unwrap_or(false);
            if alive {
                let _ = events.send(BlePlatformEvent::Log(format!(
                    "Windows BLE discovery failed for peer={peer_id} (addr={addr}): {err}"
                )));
            }
        }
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
    write_tx: Mutex<Option<Sender<CentralWriteJob>>>,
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
            next_peer_id: 10,
            next_link_gen: 1,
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
            target_service_guid: None,
            central_peers: HashMap::new(),
            addr_to_peer: HashMap::new(),
            peer_to_addr: HashMap::new(),
            addr_types: HashMap::new(),
            in_flight_discoveries: HashSet::new(),
            discovered_meta_addrs: HashSet::new(),
            last_discovery_attempt: HashMap::new(),
        }));

        let core = Arc::new(BackendCore::new(
            if is_peripheral {
                Role::Peripheral
            } else {
                Role::Central
            },
            super::win_core::Timings::default(),
            Arc::new(WinRtTransport),
            events.clone(),
            initial_state,
        ));

        let (write_tx, write_rx) = mpsc::channel();
        let write_tx_opt = if is_peripheral {
            drop(write_rx);
            None
        } else {
            let spawned = std::thread::Builder::new()
                .name("mds-ble-win-write".to_owned())
                .spawn({
                    let weak_state = Arc::downgrade(&state_arc);
                    let ev = events.clone();
                    move || run_write_worker_loop(weak_state, ev, write_rx)
                });
            match spawned {
                Ok(handle) => {
                    drop(handle);
                    Some(write_tx)
                }
                Err(_) => {
                    drop(write_tx);
                    None
                }
            }
        };

        let backend = Arc::new(Self {
            is_peripheral,
            outbound_uuid: outbound_uuid.to_owned(),
            inbound_uuid: inbound_uuid.to_owned(),
            state: state_arc,
            core,
            events: events.clone(),
            write_tx: Mutex::new(write_tx_opt),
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
        let uuids = match self.char_uuids_for_service(target_guid) {
            Some(u) => u,
            None => return false,
        };

        self.stop_scanning();

        let setup: Result<(BluetoothLEAdvertisementWatcher, i64, i64), String> = (|| {
            if self.adapter_state() != BleAdapterState::PoweredOn {
                return Err("Bluetooth adapter not powered on".to_owned());
            }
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

            let weak_w = Arc::downgrade(&self.state);
            let ev_w = self.events.clone();
            let r_token = watcher
                .Received(&TypedEventHandler::new(
                    move |_w: Ref<'_, BluetoothLEAdvertisementWatcher>,
                          args: Ref<'_, BluetoothLEAdvertisementReceivedEventArgs>|
                          -> windows::core::Result<()> {
                        let Some(a) = args.as_ref() else { return Ok(()); };
                        let Ok(addr) = a.BluetoothAddress() else { return Ok(()); };
                        if addr == 0 {
                            return Ok(());
                        }
                        let addr_type = a
                            .BluetoothAddressType()
                            .unwrap_or(BluetoothAddressType::Unspecified);
                        let rssi = a.RawSignalStrengthInDBm().ok();
                        let Some(st_arc) = weak_w.upgrade() else { return Ok(()); };

                        let spawn_job = {
                            let mut guard = lock_win_state(&st_arc);
                            if guard.shut_down || guard.scanning_uuid != Some(target_guid) {
                                None
                            } else if guard.in_flight_discoveries.contains(&addr)
                                || guard.discovered_meta_addrs.contains(&addr)
                                || guard
                                    .last_discovery_attempt
                                    .get(&addr)
                                    .map(|t| t.elapsed() < DISCOVERY_RETRY_INTERVAL)
                                    .unwrap_or(false)
                            {
                                None
                            } else {
                                guard.in_flight_discoveries.insert(addr);
                                guard.last_discovery_attempt.insert(addr, Instant::now());
                                guard.addr_types.insert(addr, addr_type);
                                let pid = if let Some(pid) = guard.addr_to_peer.get(&addr).copied() {
                                    pid
                                } else {
                                    let new_pid = guard.next_peer_id.max(10);
                                    guard.next_peer_id = new_pid.saturating_add(1);
                                    guard.addr_to_peer.insert(addr, new_pid);
                                    guard.peer_to_addr.insert(new_pid, addr);
                                    new_pid
                                };
                                Some((pid, uuids))
                            }
                        };

                        if let Some((peer_id, uuids)) = spawn_job {
                            let weak_job = Arc::downgrade(&st_arc);
                            let ev_job = ev_w.clone();
                            let spawned = std::thread::Builder::new()
                                .name(format!("mds-ble-disc-{peer_id}"))
                                .spawn(move || {
                                    run_central_discovery_worker(
                                        weak_job, ev_job, addr, addr_type, peer_id, uuids, rssi,
                                    );
                                });
                            if spawned.is_err() {
                                lock_win_state(&st_arc).in_flight_discoveries.remove(&addr);
                            }
                        }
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
                    return false;
                }
                guard.watcher = Some(watcher);
                guard.watcher_received_token = Some(r_token);
                guard.watcher_stopped_token = Some(s_token);
                guard.scanning_uuid = Some(target_guid);
                guard.target_service_guid = Some(target_guid);
                guard.discovered_meta_addrs.clear();
                guard.last_discovery_attempt.clear();
                true
            }
            Err(e) => {
                let _ = self
                    .events
                    .send(BlePlatformEvent::Log(format!("Windows StartScanning failed: {e}")));
                false
            }
        }
    }

    fn stop_scanning(&self) {
        let (watcher, r_token, s_token) = {
            let mut guard = lock_win_state(&self.state);
            guard.scanning_uuid = None;
            (
                guard.watcher.take(),
                guard.watcher_received_token.take(),
                guard.watcher_stopped_token.take(),
            )
        };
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

    fn open_link(&self, peer_id: u64) -> bool {
        if self.is_peripheral {
            return false;
        }
        if self.adapter_state() != BleAdapterState::PoweredOn {
            return false;
        }

        {
            let guard = lock_win_state(&self.state);
            if let Some(p) = guard.central_peers.get(&peer_id) {
                if p.link_open {
                    return true;
                }
            }
        }

        let needs_resolve = {
            let guard = lock_win_state(&self.state);
            !guard.central_peers.contains_key(&peer_id)
        };
        if needs_resolve {
            let resolve_info = {
                let guard = lock_win_state(&self.state);
                guard.peer_to_addr.get(&peer_id).and_then(|addr| {
                    let svc_guid = guard.target_service_guid?;
                    let uuids = self.char_uuids_for_service(svc_guid)?;
                    let addr_type = guard
                        .addr_types
                        .get(addr)
                        .copied()
                        .unwrap_or(BluetoothAddressType::Unspecified);
                    Some((*addr, addr_type, uuids))
                })
            };
            let Some((addr, addr_type, uuids)) = resolve_info else {
                let _ = self.events.send(BlePlatformEvent::Log(format!(
                    "Windows open_link({peer_id}) failed: unknown peer address"
                )));
                return false;
            };
            match resolve_central_gatt(addr, addr_type, uuids) {
                Ok(res) => {
                    let mut guard = lock_win_state(&self.state);
                    if guard.shut_down {
                        return false;
                    }
                    guard.central_peers.entry(peer_id).or_insert_with(|| WinCentralPeer {
                        addr,
                        link_gen: 0,
                        device: res.device,
                        session: res.session,
                        write_char: res.write_char,
                        notify_char: res.notify_char,
                        mtu_payload: res.mtu_payload,
                        notify_token: None,
                        conn_token: None,
                        in_flight_write: false,
                        link_open: false,
                    });
                    guard.discovered_meta_addrs.insert(addr);
                }
                Err(e) => {
                    let _ = self.events.send(BlePlatformEvent::Log(format!(
                        "Windows open_link({peer_id}) GATT resolve failed: {e}"
                    )));
                    return false;
                }
            }
        }

        let (device, notify_char, session, fallback_mtu, addr, link_gen) = {
            let mut guard = lock_win_state(&self.state);
            let Some(p) = guard.central_peers.get(&peer_id) else {
                return false;
            };
            let info = (
                p.device.clone(),
                p.notify_char.clone(),
                p.session.clone(),
                p.mtu_payload,
                p.addr,
            );
            let gen = guard.next_link_gen.max(1);
            guard.next_link_gen = gen.saturating_add(1);
            (info.0, info.1, info.2, info.3, info.4, gen)
        };
        if let Some(s) = &session {
            let _ = s.SetMaintainConnection(true);
        }

        let weak_n = Arc::downgrade(&self.state);
        let ev_n = self.events.clone();
        let Ok(n_token) = notify_char.ValueChanged(&TypedEventHandler::new(
            move |_ch: Ref<'_, GattCharacteristic>,
                  args: Ref<'_, GattValueChangedEventArgs>|
                  -> windows::core::Result<()> {
                let Some(a) = args.as_ref() else { return Ok(()); };
                let Ok(buf) = a.CharacteristicValue() else { return Ok(()); };
                let Ok(bytes) = slice_from_buffer(&buf) else { return Ok(()); };
                if bytes.is_empty() {
                    return Ok(());
                }
                if let Some(st_arc) = weak_n.upgrade() {
                    let guard = lock_win_state(&st_arc);
                    if guard.shut_down {
                        return Ok(());
                    }
                    let active = guard
                        .central_peers
                        .get(&peer_id)
                        .map(|p| p.link_open && p.link_gen == link_gen)
                        .unwrap_or(false);
                    if active {
                        let _ = ev_n.send(BlePlatformEvent::FragmentReceived {
                            peer_id,
                            bytes,
                        });
                    }
                }
                Ok(())
            },
        )) else {
            return false;
        };

        let weak_d = Arc::downgrade(&self.state);
        let ev_d = self.events.clone();
        let Ok(c_token) = device.ConnectionStatusChanged(&TypedEventHandler::new(
            move |dev: Ref<'_, BluetoothLEDevice>,
                  _args: Ref<'_, IInspectable>|
                  -> windows::core::Result<()> {
                let disconnected = dev
                    .as_ref()
                    .and_then(|d| d.ConnectionStatus().ok())
                    .map(|s| s == BluetoothConnectionStatus::Disconnected)
                    .unwrap_or(false);
                if disconnected {
                    if let Some(st_arc) = weak_d.upgrade() {
                        remove_central_peer(
                            &st_arc,
                            &ev_d,
                            peer_id,
                            Some(link_gen),
                            "WinRT ConnectionStatusChanged(Disconnected)",
                            true,
                        );
                    }
                }
                Ok(())
            },
        )) else {
            let _ = notify_char.RemoveValueChanged(n_token);
            return false;
        };

        let (old_n, old_c, alive) = {
            let mut guard = lock_win_state(&self.state);
            let shut = guard.shut_down;
            match guard.central_peers.get_mut(&peer_id) {
                Some(p) if !shut => {
                    p.link_gen = link_gen;
                    let old_n = p.notify_token.replace(n_token);
                    let old_c = p.conn_token.replace(c_token);
                    (old_n, old_c, true)
                }
                _ => (None, None, false),
            }
        };
        if let Some(t) = old_n {
            let _ = notify_char.RemoveValueChanged(t);
        }
        if let Some(t) = old_c {
            let _ = device.RemoveConnectionStatusChanged(t);
        }
        if !alive {
            let _ = notify_char.RemoveValueChanged(n_token);
            let _ = device.RemoveConnectionStatusChanged(c_token);
            return false;
        }

        let cccd_res = notify_char
            .WriteClientCharacteristicConfigurationDescriptorAsync(
                GattClientCharacteristicConfigurationDescriptorValue::Notify,
            )
            .ok()
            .map(|op| wait_op!(op, CCCD_TIMEOUT));
        let cccd_ok = matches!(
            cccd_res,
            Some(Ok(st)) if st == GattCommunicationStatus::Success
        );
        if !cccd_ok {
            let mut guard = lock_win_state(&self.state);
            if let Some(p) = guard.central_peers.get_mut(&peer_id) {
                p.notify_token = None;
                p.conn_token = None;
            }
            drop(guard);
            let _ = notify_char.RemoveValueChanged(n_token);
            let _ = device.RemoveConnectionStatusChanged(c_token);
            let _ = self.events.send(BlePlatformEvent::Log(format!(
                "Windows open_link({peer_id}) CCCD Notify subscribe failed"
            )));
            return false;
        }

        let mtu_payload = central_mtu_payload(&session, fallback_mtu);
        let opened = {
            let mut guard = lock_win_state(&self.state);
            if guard.shut_down || self.core.adapter_state() != BleAdapterState::PoweredOn {
                false
            } else if let Some(p) = guard.central_peers.get_mut(&peer_id) {
                if p.link_gen != link_gen {
                    false
                } else {
                    p.link_open = true;
                    p.mtu_payload = mtu_payload;
                    p.addr = addr;
                    let _ = self.events.send(BlePlatformEvent::PeerConnected {
                        peer_id,
                        mtu_payload,
                    });
                    true
                }
            } else {
                false
            }
        };
        if opened {
            true
        } else {
            remove_central_peer(
                &self.state,
                &self.events,
                peer_id,
                Some(link_gen),
                "open_link closed before connect completed",
                false,
            );
            false
        }
    }

    fn close_link(&self, peer_id: u64) {
        if self.is_peripheral {
            self.core.close_link(peer_id);
            return;
        }

        let (was_open, removed) = {
            let mut guard = lock_win_state(&self.state);
            let mut r = guard.central_peers.remove(&peer_id);
            let mut was_open = false;
            if let Some(p) = r.as_mut() {
                guard.discovered_meta_addrs.remove(&p.addr);
                was_open = p.link_open;
                p.link_open = false;
                p.in_flight_write = false;
                if was_open {
                    let _ = self.events.send(BlePlatformEvent::PeerDisconnected {
                        peer_id,
                        reason: "Closed by local close_link request".to_owned(),
                    });
                }
            }
            (was_open, r)
        };
        if let Some(mut p) = removed {
            if let Some(t) = p.notify_token.take() {
                let _ = p.notify_char.RemoveValueChanged(t);
            }
            if let Some(t) = p.conn_token.take() {
                let _ = p.device.RemoveConnectionStatusChanged(t);
            }
            if was_open {
                // Politely clear CCCD Notify so remote Peripheral sees unsubscribe promptly,
                // then close GATT session & device to release the BLE link on Windows.
                if let Ok(op) = p.notify_char.WriteClientCharacteristicConfigurationDescriptorAsync(
                    GattClientCharacteristicConfigurationDescriptorValue::None,
                ) {
                    let _ = wait_op!(op, UNSUBSCRIBE_TIMEOUT);
                }
            }
            if let Some(s) = &p.session {
                let _ = s.SetMaintainConnection(false);
                let _ = s.Close();
            }
            let _ = p.device.Close();
        }
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        if fragment.is_empty() {
            return BleWriteResult::Unavailable;
        }
        if self.adapter_state() != BleAdapterState::PoweredOn {
            return BleWriteResult::Unavailable;
        }

        if self.is_peripheral {
            // #549：发起与等待都在发送线程池上；这里只登记在途并立刻返回。
            return self.core.write_fragment(peer_id, fragment);
        } else {
            let job = {
                let mut guard = lock_win_state(&self.state);
                if guard.shut_down {
                    return BleWriteResult::Unavailable;
                }
                let Some(p) = guard.central_peers.get_mut(&peer_id) else {
                    return BleWriteResult::Unavailable;
                };
                if !p.link_open {
                    return BleWriteResult::Unavailable;
                }
                if p.in_flight_write {
                    return BleWriteResult::Backpressured;
                }
                p.in_flight_write = true;
                CentralWriteJob {
                    peer_id,
                    link_gen: p.link_gen,
                    write_char: p.write_char.clone(),
                    bytes: fragment.to_vec(),
                }
            };
            let sent = {
                let tx_guard = self.write_tx.lock().unwrap_or_else(|e| e.into_inner());
                match tx_guard.as_ref() {
                    Some(tx) => tx.send(job).is_ok(),
                    None => false,
                }
            };
            if !sent {
                if let Some(p) = lock_win_state(&self.state)
                    .central_peers
                    .get_mut(&peer_id)
                {
                    p.in_flight_write = false;
                }
                return BleWriteResult::Unavailable;
            }
            BleWriteResult::Accepted
        }
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        if self.is_peripheral {
            self.core.client_mtu(peer_id).unwrap_or(20)
        } else {
            let (session, fallback) = {
                let guard = lock_win_state(&self.state);
                match guard.central_peers.get(&peer_id) {
                    Some(p) => (p.session.clone(), p.mtu_payload),
                    None => return 20,
                }
            };
            central_mtu_payload(&session, fallback)
        }
    }

    fn shutdown(&self) {
        // 先让核心关门：此后所有迟到回调（在途写完成、订阅变化、射频事件）一律作废。
        self.core.shutdown();
        self.stop_scanning();
        {
            let mut tx_guard = self.write_tx.lock().unwrap_or_else(|e| e.into_inner());
            tx_guard.take();
        }

        let (radio, radio_token, provider, in_char, out_char, w_token, s_token, central_peers) = {
            let mut guard = lock_win_state(&self.state);
            if guard.shut_down {
                return;
            }
            guard.shut_down = true;
            guard.service_guid = None;
            guard.target_service_guid = None;
            guard.meta_char = None;
            guard.addr_to_peer.clear();
            guard.peer_to_addr.clear();
            guard.addr_types.clear();
            guard.in_flight_discoveries.clear();
            guard.discovered_meta_addrs.clear();
            guard.last_discovery_attempt.clear();
            (
                guard.radio.take(),
                guard.radio_state_token.take(),
                guard.provider.take(),
                guard.inbound_char.take(),
                guard.notify_local.take(),
                guard.write_token.take(),
                guard.sub_token.take(),
                std::mem::take(&mut guard.central_peers),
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
        for (_, peer) in central_peers {
            cleanup_central_peer_handles(&peer);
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
