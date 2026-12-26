//! macOS CoreBluetooth backend (thin safe wrapper over `macos_cb.m`).

use crate::{
    BleAdapterState, BleGattRole, BlePlatformBackend, BlePlatformEvent, BleProbeReport, BleRole,
    BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};

type StateFn = extern "C" fn(*mut c_void, u8);
type DiscoverFn = extern "C" fn(*mut c_void, u64, *const u8, usize, i16);
type ConnectFn = extern "C" fn(*mut c_void, u64, i32);
type DisconnectFn = extern "C" fn(*mut c_void, u64, *const c_char);
type FragmentFn = extern "C" fn(*mut c_void, u64, *const u8, usize);
type ReadyFn = extern "C" fn(*mut c_void, u64);
type LogFn = extern "C" fn(*mut c_void, *const c_char);

extern "C" {
    fn mds_cb_probe_state(out_auth_raw: *mut i32) -> u8;
    fn mds_cb_create(
        is_peripheral: u8,
        meta_uuid: *const c_char,
        outbound_uuid: *const c_char,
        inbound_uuid: *const c_char,
        ctx: *mut c_void,
        on_state: StateFn,
        on_discover: DiscoverFn,
        on_connect: ConnectFn,
        on_disconnect: DisconnectFn,
        on_fragment: FragmentFn,
        on_ready: ReadyFn,
        on_log: LogFn,
    ) -> *mut c_void;
    fn mds_cb_adapter_state(handle: *mut c_void) -> u8;
    fn mds_cb_start_advertising(
        handle: *mut c_void,
        service_uuid: *const c_char,
        meta: *const u8,
        meta_len: usize,
    ) -> u8;
    fn mds_cb_stop_advertising(handle: *mut c_void);
    fn mds_cb_start_scanning(handle: *mut c_void, service_uuid: *const c_char) -> u8;
    fn mds_cb_stop_scanning(handle: *mut c_void);
    fn mds_cb_open_link(handle: *mut c_void, peer_id: u64) -> u8;
    fn mds_cb_close_link(handle: *mut c_void, peer_id: u64);
    fn mds_cb_write_fragment(
        handle: *mut c_void,
        peer_id: u64,
        bytes: *const u8,
        len: usize,
    ) -> i32;
    fn mds_cb_negotiated_mtu(handle: *mut c_void, peer_id: u64) -> i32;
    fn mds_cb_destroy(handle: *mut c_void);
}

struct CallbackCtx {
    tx: Mutex<Sender<BlePlatformEvent>>,
}

extern "C" fn cb_state(ctx: *mut c_void, state: u8) {
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    if let Some(st) = BleAdapterState::from_u8(state) {
        if let Ok(tx) = c.tx.lock() {
            let _ = tx.send(BlePlatformEvent::AdapterStateChanged(st));
        }
    }
}

extern "C" fn cb_discover(
    ctx: *mut c_void,
    peer_id: u64,
    meta: *const u8,
    meta_len: usize,
    rssi: i16,
) {
    if ctx.is_null() || meta.is_null() {
        return;
    }
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    let bytes = unsafe { std::slice::from_raw_parts(meta, meta_len) }.to_vec();
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::PeerDiscovered {
            peer_id,
            meta_bytes: bytes,
            rssi: Some(rssi),
        });
    }
}

extern "C" fn cb_connect(ctx: *mut c_void, peer_id: u64, mtu_payload: i32) {
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::PeerConnected {
            peer_id,
            mtu_payload,
        });
    }
}

extern "C" fn cb_disconnect(ctx: *mut c_void, peer_id: u64, reason: *const c_char) {
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    let text = if reason.is_null() {
        "disconnected".to_owned()
    } else {
        unsafe { CStr::from_ptr(reason) }
            .to_string_lossy()
            .into_owned()
    };
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::PeerDisconnected {
            peer_id,
            reason: text,
        });
    }
}

extern "C" fn cb_fragment(ctx: *mut c_void, peer_id: u64, bytes: *const u8, len: usize) {
    if ctx.is_null() || bytes.is_null() {
        return;
    }
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    let data = unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec();
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::FragmentReceived {
            peer_id,
            bytes: data,
        });
    }
}

extern "C" fn cb_ready(ctx: *mut c_void, peer_id: u64) {
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::ReadyToWrite { peer_id });
    }
}

extern "C" fn cb_log(ctx: *mut c_void, msg: *const c_char) {
    if ctx.is_null() || msg.is_null() {
        return;
    }
    let c = unsafe { &*(ctx as *const CallbackCtx) };
    let text = unsafe { CStr::from_ptr(msg) }.to_string_lossy().into_owned();
    if let Ok(tx) = c.tx.lock() {
        let _ = tx.send(BlePlatformEvent::Log(text));
    }
}

pub fn probe() -> BleProbeReport {
    let mut auth_raw: i32 = -1;
    let raw_state = unsafe { mds_cb_probe_state(&mut auth_raw) };
    let state = BleAdapterState::from_u8(raw_state).unwrap_or(BleAdapterState::Unsupported);
    let auth_label = match auth_raw {
        0 => "notDetermined",
        1 => "restricted",
        2 => "denied",
        3 => "allowedAlways",
        _ => "unknown",
    };
    let ok = state == BleAdapterState::PoweredOn;
    BleProbeReport {
        platform: "macos".to_owned(),
        backend: "CoreBluetooth.framework (Objective-C bridge)".to_owned(),
        adapter_state: state,
        adapter_name: Some("Apple CoreBluetooth Controller".to_owned()),
        adapter_address: None,
        supports_central: ok,
        supports_peripheral: ok,
        supports_unicast_notify: ok,
        can_host_direction_a: ok,
        can_join_direction_a: ok,
        can_host_direction_b: ok,
        can_join_direction_b: ok,
        bluez_version: None,
        dbus_policy_note: None,
        gpl_libraries_linked: vec![],
        detail: format!("CBManager.authorization={auth_label} (raw={auth_raw})"),
    }
}

pub struct MacOsBleBackend {
    handle: Mutex<*mut c_void>,
    is_peripheral: bool,
    _ctx: Box<CallbackCtx>,
}

unsafe impl Send for MacOsBleBackend {}
unsafe impl Sync for MacOsBleBackend {}

impl MacOsBleBackend {
    pub fn new(
        role: BleRole,
        topology: BleTopology,
        events: Sender<BlePlatformEvent>,
    ) -> Result<Arc<Self>, String> {
        let gatt_role = BleGattRole::for_session(role, topology);
        let is_peripheral = gatt_role == BleGattRole::Peripheral;
        let (outbound_uuid, inbound_uuid) = BleGattRole::characteristic_uuids(role, topology);

        let c_meta = CString::new(CHAR_ROOM_META_UUID).map_err(|e| e.to_string())?;
        let c_out = CString::new(outbound_uuid).map_err(|e| e.to_string())?;
        let c_in = CString::new(inbound_uuid).map_err(|e| e.to_string())?;

        let mut ctx = Box::new(CallbackCtx {
            tx: Mutex::new(events),
        });
        let raw_ctx = (&mut *ctx as *mut CallbackCtx) as *mut c_void;

        let handle = unsafe {
            mds_cb_create(
                u8::from(is_peripheral),
                c_meta.as_ptr(),
                c_out.as_ptr(),
                c_in.as_ptr(),
                raw_ctx,
                cb_state,
                cb_discover,
                cb_connect,
                cb_disconnect,
                cb_fragment,
                cb_ready,
                cb_log,
            )
        };
        if handle.is_null() {
            return Err("failed to initialize macOS CoreBluetooth controller".to_owned());
        }
        Ok(Arc::new(Self {
            handle: Mutex::new(handle),
            is_peripheral,
            _ctx: ctx,
        }))
    }
}

impl BlePlatformBackend for MacOsBleBackend {
    fn adapter_state(&self) -> BleAdapterState {
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return BleAdapterState::PoweredOff;
        }
        BleAdapterState::from_u8(unsafe { mds_cb_adapter_state(*guard) })
            .unwrap_or(BleAdapterState::PoweredOff)
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        // macOS CBPeripheralManager cannot forcibly disconnect a single Central; Central can cancelPeripheralConnection.
        !self.is_peripheral
    }

    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        let Ok(c_uuid) = CString::new(service_uuid) else {
            return false;
        };
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return false;
        }
        unsafe { mds_cb_start_advertising(*guard, c_uuid.as_ptr(), meta_bytes.as_ptr(), meta_bytes.len()) != 0 }
    }

    fn stop_advertising(&self) {
        let guard = self.handle.lock().unwrap();
        if !guard.is_null() {
            unsafe { mds_cb_stop_advertising(*guard) };
        }
    }

    fn start_scanning(&self, service_uuid: &str) -> bool {
        let Ok(c_uuid) = CString::new(service_uuid) else {
            return false;
        };
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return false;
        }
        unsafe { mds_cb_start_scanning(*guard, c_uuid.as_ptr()) != 0 }
    }

    fn stop_scanning(&self) {
        let guard = self.handle.lock().unwrap();
        if !guard.is_null() {
            unsafe { mds_cb_stop_scanning(*guard) };
        }
    }

    fn open_link(&self, peer_id: u64) -> bool {
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return false;
        }
        unsafe { mds_cb_open_link(*guard, peer_id) != 0 }
    }

    fn close_link(&self, peer_id: u64) {
        let guard = self.handle.lock().unwrap();
        if !guard.is_null() {
            unsafe { mds_cb_close_link(*guard, peer_id) };
        }
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return BleWriteResult::Unavailable;
        }
        match unsafe { mds_cb_write_fragment(*guard, peer_id, fragment.as_ptr(), fragment.len()) } {
            0 => BleWriteResult::Accepted,
            1 => BleWriteResult::Backpressured,
            _ => BleWriteResult::Unavailable,
        }
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        let guard = self.handle.lock().unwrap();
        if guard.is_null() {
            return 20;
        }
        unsafe { mds_cb_negotiated_mtu(*guard, peer_id) }
    }

    fn shutdown(&self) {
        let mut guard = self.handle.lock().unwrap();
        if !guard.is_null() {
            unsafe { mds_cb_destroy(*guard) };
            *guard = std::ptr::null_mut();
        }
    }
}

impl Drop for MacOsBleBackend {
    fn drop(&mut self) {
        self.shutdown();
    }
}
