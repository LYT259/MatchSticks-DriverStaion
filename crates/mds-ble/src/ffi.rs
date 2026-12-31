//! Safe Rust wrapper over `DSCoreBluetoothProtoFFI` C ABI (`Sources/DSCoreBluetoothProtoFFI/`).

use crate::{
    BleAdapterState, BleAdvertisingFailReason, BlePlatformBackend, BleScanStopReason, BleTopology,
    BleWriteResult,
};
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::{Arc, Mutex};

#[repr(C)]
struct MdsBleHostOpaque {
    _private: [u8; 0],
}

#[repr(C)]
struct MdsBleClientOpaque {
    _private: [u8; 0],
}

type StartAdvertisingFn =
    extern "C" fn(*mut c_void, *const c_char, *const u8, usize) -> u8;
type StopFn = extern "C" fn(*mut c_void);
type StartScanningFn = extern "C" fn(*mut c_void, *const c_char) -> u8;
type PeerBoolFn = extern "C" fn(*mut c_void, u64) -> u8;
type PeerVoidFn = extern "C" fn(*mut c_void, u64);
type WriteFragmentFn = extern "C" fn(*mut c_void, u64, *const u8, usize) -> i32;
type NegotiatedMtuFn = extern "C" fn(*mut c_void, u64) -> i32;
type JsonCallbackFn = extern "C" fn(*mut c_void, *const c_char);

extern "C" {
    fn mds_ble_service_uuid(
        room_code: *const c_char,
        topology: u8,
        out_uuid: *mut c_char,
        out_cap: usize,
    ) -> i32;
    fn mds_ble_characteristic_uuid(kind: u8, out_uuid: *mut c_char, out_cap: usize) -> i32;
    fn mds_ble_encode_room_meta(
        topology: u8,
        display_name: *const c_char,
        out_buf: *mut u8,
        out_cap: usize,
    ) -> i32;
    fn mds_ble_decode_room_meta(
        data: *const u8,
        len: usize,
        out_topology: *mut u8,
        out_name: *mut c_char,
        out_name_cap: usize,
    ) -> i32;

    fn mds_ble_host_new(
        ctx: *mut c_void,
        topology: u8,
        can_active_disconnect: u8,
        seed: u64,
        start_advertising: Option<StartAdvertisingFn>,
        stop_advertising: Option<StopFn>,
        start_scanning: Option<StartScanningFn>,
        stop_scanning: Option<StopFn>,
        open_link: Option<PeerBoolFn>,
        close_link: Option<PeerVoidFn>,
        write_fragment: Option<WriteFragmentFn>,
        negotiated_mtu: Option<NegotiatedMtuFn>,
        on_output_json: Option<JsonCallbackFn>,
        on_event_json: Option<JsonCallbackFn>,
    ) -> *mut MdsBleHostOpaque;
    fn mds_ble_host_free(handle: *mut MdsBleHostOpaque);
    fn mds_ble_host_create_room(
        handle: *mut MdsBleHostOpaque,
        name: *const c_char,
        out_code: *mut c_char,
        out_code_cap: usize,
    ) -> i32;
    fn mds_ble_host_set_ready(handle: *mut MdsBleHostOpaque, ready: u8) -> i32;
    fn mds_ble_host_set_duration(handle: *mut MdsBleHostOpaque, phase: u8, seconds: i32) -> i32;
    fn mds_ble_host_start_match(handle: *mut MdsBleHostOpaque) -> i32;
    fn mds_ble_host_abort_match(handle: *mut MdsBleHostOpaque) -> i32;
    fn mds_ble_host_return_to_lobby(handle: *mut MdsBleHostOpaque) -> i32;
    fn mds_ble_host_close_room(handle: *mut MdsBleHostOpaque) -> i32;
    fn mds_ble_host_step(handle: *mut MdsBleHostOpaque) -> i32;
    fn mds_ble_host_on_discover(
        handle: *mut MdsBleHostOpaque,
        peer_id: u64,
        meta_bytes: *const u8,
        meta_len: usize,
    ) -> i32;
    fn mds_ble_host_on_connect(handle: *mut MdsBleHostOpaque, peer_id: u64) -> i32;
    fn mds_ble_host_on_disconnect(handle: *mut MdsBleHostOpaque, peer_id: u64) -> i32;
    fn mds_ble_host_on_fragment(
        handle: *mut MdsBleHostOpaque,
        peer_id: u64,
        bytes: *const u8,
        len: usize,
    ) -> i32;
    fn mds_ble_host_on_ready_to_write(handle: *mut MdsBleHostOpaque, peer_id: u64) -> i32;
    fn mds_ble_host_on_adapter_state(handle: *mut MdsBleHostOpaque, state: u8) -> i32;
    fn mds_ble_host_on_scan_stopped(handle: *mut MdsBleHostOpaque, reason: u8) -> i32;
    fn mds_ble_host_on_advertising_failed(handle: *mut MdsBleHostOpaque, reason: u8) -> i32;
    fn mds_ble_host_status_json(handle: *mut MdsBleHostOpaque) -> *mut c_char;

    fn mds_ble_client_new(
        ctx: *mut c_void,
        topology: u8,
        seed: u64,
        start_advertising: Option<StartAdvertisingFn>,
        stop_advertising: Option<StopFn>,
        start_scanning: Option<StartScanningFn>,
        stop_scanning: Option<StopFn>,
        open_link: Option<PeerBoolFn>,
        close_link: Option<PeerVoidFn>,
        write_fragment: Option<WriteFragmentFn>,
        negotiated_mtu: Option<NegotiatedMtuFn>,
        on_output_json: Option<JsonCallbackFn>,
        on_event_json: Option<JsonCallbackFn>,
    ) -> *mut MdsBleClientOpaque;
    fn mds_ble_client_free(handle: *mut MdsBleClientOpaque);
    fn mds_ble_client_start_discovery(
        handle: *mut MdsBleClientOpaque,
        room_code: *const c_char,
        display_name: *const c_char,
    ) -> i32;
    fn mds_ble_client_stop_discovery(handle: *mut MdsBleClientOpaque) -> i32;
    fn mds_ble_client_join(
        handle: *mut MdsBleClientOpaque,
        room_code: *const c_char,
        name: *const c_char,
        target_peer_id: u64,
    ) -> i32;
    fn mds_ble_client_set_ready(handle: *mut MdsBleClientOpaque, ready: u8) -> i32;
    fn mds_ble_client_leave(handle: *mut MdsBleClientOpaque) -> i32;
    fn mds_ble_client_attempt_reconnect(handle: *mut MdsBleClientOpaque) -> i32;
    fn mds_ble_client_step(handle: *mut MdsBleClientOpaque) -> i32;
    fn mds_ble_client_on_discover(
        handle: *mut MdsBleClientOpaque,
        peer_id: u64,
        meta_bytes: *const u8,
        meta_len: usize,
    ) -> i32;
    fn mds_ble_client_on_connect(handle: *mut MdsBleClientOpaque, peer_id: u64) -> i32;
    fn mds_ble_client_on_disconnect(handle: *mut MdsBleClientOpaque, peer_id: u64, reason_code: u8) -> i32;
    fn mds_ble_client_on_fragment(
        handle: *mut MdsBleClientOpaque,
        peer_id: u64,
        bytes: *const u8,
        len: usize,
    ) -> i32;
    fn mds_ble_client_on_ready_to_write(handle: *mut MdsBleClientOpaque) -> i32;
    fn mds_ble_client_on_adapter_state(handle: *mut MdsBleClientOpaque, state: u8) -> i32;
    fn mds_ble_client_on_scan_stopped(handle: *mut MdsBleClientOpaque, reason: u8) -> i32;
    fn mds_ble_client_on_advertising_failed(handle: *mut MdsBleClientOpaque, reason: u8) -> i32;
    fn mds_ble_client_status_json(handle: *mut MdsBleClientOpaque) -> *mut c_char;

    fn mds_ble_free_string(s: *mut c_char);
}

pub fn service_uuid(room_code: &str, topology: BleTopology) -> Option<String> {
    let c_code = CString::new(room_code).ok()?;
    let mut buf = [0u8; 64];
    let rc = unsafe {
        mds_ble_service_uuid(
            c_code.as_ptr(),
            topology as u8,
            buf.as_mut_ptr() as *mut c_char,
            buf.len(),
        )
    };
    if rc <= 0 {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(buf.as_ptr() as *const c_char) };
    cstr.to_str().ok().map(|s| s.to_owned())
}

pub fn characteristic_uuid(kind: u8) -> Option<String> {
    let mut buf = [0u8; 64];
    let rc = unsafe {
        mds_ble_characteristic_uuid(kind, buf.as_mut_ptr() as *mut c_char, buf.len())
    };
    if rc <= 0 {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(buf.as_ptr() as *const c_char) };
    cstr.to_str().ok().map(|s| s.to_owned())
}

pub fn encode_room_meta(topology: BleTopology, display_name: &str) -> Option<Vec<u8>> {
    let c_name = CString::new(display_name).ok()?;
    let mut buf = [0u8; 64];
    let rc = unsafe {
        mds_ble_encode_room_meta(topology as u8, c_name.as_ptr(), buf.as_mut_ptr(), buf.len())
    };
    if rc <= 0 {
        return None;
    }
    Some(buf[..rc as usize].to_vec())
}

pub fn decode_room_meta(data: &[u8]) -> Option<(BleTopology, String)> {
    let mut topo_raw = 0u8;
    let mut name_buf = [0u8; 64];
    let rc = unsafe {
        mds_ble_decode_room_meta(
            data.as_ptr(),
            data.len(),
            &mut topo_raw,
            name_buf.as_mut_ptr() as *mut c_char,
            name_buf.len(),
        )
    };
    if rc <= 0 {
        return None;
    }
    let topo = BleTopology::from_u8(topo_raw)?;
    let name = unsafe { CStr::from_ptr(name_buf.as_ptr() as *const c_char) }
        .to_str()
        .ok()?
        .to_owned();
    Some((topo, name))
}

struct BridgeContext {
    backend: Arc<dyn BlePlatformBackend>,
    on_output: Mutex<Box<dyn FnMut(String) + Send>>,
    on_event: Mutex<Box<dyn FnMut(String) + Send>>,
}

extern "C" fn cb_start_advertising(
    ctx: *mut c_void,
    service_uuid: *const c_char,
    meta_bytes: *const u8,
    meta_len: usize,
) -> u8 {
    if ctx.is_null() || service_uuid.is_null() || meta_bytes.is_null() {
        return 0;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    let Ok(uuid) = unsafe { CStr::from_ptr(service_uuid) }.to_str() else {
        return 0;
    };
    let meta = unsafe { std::slice::from_raw_parts(meta_bytes, meta_len) };
    u8::from(bridge.backend.start_advertising(uuid, meta))
}

extern "C" fn cb_stop_advertising(ctx: *mut c_void) {
    if ctx.is_null() {
        return;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    bridge.backend.stop_advertising();
}

extern "C" fn cb_start_scanning(ctx: *mut c_void, service_uuid: *const c_char) -> u8 {
    if ctx.is_null() || service_uuid.is_null() {
        return 0;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    let Ok(uuid) = unsafe { CStr::from_ptr(service_uuid) }.to_str() else {
        return 0;
    };
    u8::from(bridge.backend.start_scanning(uuid))
}

extern "C" fn cb_stop_scanning(ctx: *mut c_void) {
    if ctx.is_null() {
        return;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    bridge.backend.stop_scanning();
}

extern "C" fn cb_open_link(ctx: *mut c_void, peer_id: u64) -> u8 {
    if ctx.is_null() {
        return 0;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    u8::from(bridge.backend.open_link(peer_id))
}

extern "C" fn cb_close_link(ctx: *mut c_void, peer_id: u64) {
    if ctx.is_null() {
        return;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    bridge.backend.close_link(peer_id);
}

extern "C" fn cb_write_fragment(
    ctx: *mut c_void,
    peer_id: u64,
    bytes: *const u8,
    len: usize,
) -> i32 {
    if ctx.is_null() || bytes.is_null() {
        return BleWriteResult::Unavailable as i32;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    let slice = unsafe { std::slice::from_raw_parts(bytes, len) };
    bridge.backend.write_fragment(peer_id, slice) as i32
}

extern "C" fn cb_negotiated_mtu(ctx: *mut c_void, peer_id: u64) -> i32 {
    if ctx.is_null() {
        return 20;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    bridge.backend.negotiated_mtu_payload(peer_id)
}

extern "C" fn cb_on_output_json(ctx: *mut c_void, json: *const c_char) {
    if ctx.is_null() || json.is_null() {
        return;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    if let Ok(text) = unsafe { CStr::from_ptr(json) }.to_str() {
        if let Ok(mut cb) = bridge.on_output.lock() {
            cb(text.to_owned());
        }
    }
}

extern "C" fn cb_on_event_json(ctx: *mut c_void, json: *const c_char) {
    if ctx.is_null() || json.is_null() {
        return;
    }
    let bridge = unsafe { &*(ctx as *const BridgeContext) };
    if let Ok(text) = unsafe { CStr::from_ptr(json) }.to_str() {
        if let Ok(mut cb) = bridge.on_event.lock() {
            cb(text.to_owned());
        }
    }
}

pub struct SwiftHostEngine {
    handle: *mut MdsBleHostOpaque,
    _ctx: Box<BridgeContext>,
}

unsafe impl Send for SwiftHostEngine {}

impl SwiftHostEngine {
    pub fn new(
        backend: Arc<dyn BlePlatformBackend>,
        topology: BleTopology,
        seed: u64,
        on_output: impl FnMut(String) + Send + 'static,
        on_event: impl FnMut(String) + Send + 'static,
    ) -> Option<Self> {
        let can_disconnect = backend.can_actively_disconnect_peer();
        let initial_state = backend.adapter_state();
        let mut ctx = Box::new(BridgeContext {
            backend,
            on_output: Mutex::new(Box::new(on_output)),
            on_event: Mutex::new(Box::new(on_event)),
        });
        let raw_ctx = (&mut *ctx as *mut BridgeContext) as *mut c_void;
        let handle = unsafe {
            mds_ble_host_new(
                raw_ctx,
                topology as u8,
                u8::from(can_disconnect),
                seed,
                Some(cb_start_advertising),
                Some(cb_stop_advertising),
                Some(cb_start_scanning),
                Some(cb_stop_scanning),
                Some(cb_open_link),
                Some(cb_close_link),
                Some(cb_write_fragment),
                Some(cb_negotiated_mtu),
                Some(cb_on_output_json),
                Some(cb_on_event_json),
            )
        };
        if handle.is_null() {
            return None;
        }
        unsafe {
            mds_ble_host_on_adapter_state(handle, initial_state as u8);
        }
        Some(Self { handle, _ctx: ctx })
    }

    pub fn create_room(&self, name: &str) -> Result<String, i32> {
        let c_name = CString::new(name).map_err(|_| -1)?;
        let mut code_buf = [0u8; 16];
        let rc = unsafe {
            mds_ble_host_create_room(
                self.handle,
                c_name.as_ptr(),
                code_buf.as_mut_ptr() as *mut c_char,
                code_buf.len(),
            )
        };
        if rc != 0 {
            return Err(rc);
        }
        let code = unsafe { CStr::from_ptr(code_buf.as_ptr() as *const c_char) }
            .to_str()
            .map_err(|_| -1)?
            .to_owned();
        Ok(code)
    }

    pub fn set_ready(&self, ready: bool) {
        unsafe {
            mds_ble_host_set_ready(self.handle, u8::from(ready));
        }
    }

    pub fn set_duration(&self, phase: u8, seconds: i32) {
        unsafe {
            mds_ble_host_set_duration(self.handle, phase, seconds);
        }
    }

    pub fn start_match(&self) {
        unsafe {
            mds_ble_host_start_match(self.handle);
        }
    }

    pub fn abort_match(&self) {
        unsafe {
            mds_ble_host_abort_match(self.handle);
        }
    }

    pub fn return_to_lobby(&self) {
        unsafe {
            mds_ble_host_return_to_lobby(self.handle);
        }
    }

    pub fn close_room(&self) {
        unsafe {
            mds_ble_host_close_room(self.handle);
        }
    }

    pub fn step(&self) {
        unsafe {
            mds_ble_host_step(self.handle);
        }
    }

    pub fn on_discover(&self, peer_id: u64, meta_bytes: &[u8]) {
        unsafe {
            mds_ble_host_on_discover(self.handle, peer_id, meta_bytes.as_ptr(), meta_bytes.len());
        }
    }

    pub fn on_connect(&self, peer_id: u64) {
        unsafe {
            mds_ble_host_on_connect(self.handle, peer_id);
        }
    }

    pub fn on_disconnect(&self, peer_id: u64) {
        unsafe {
            mds_ble_host_on_disconnect(self.handle, peer_id);
        }
    }

    pub fn on_fragment(&self, peer_id: u64, bytes: &[u8]) {
        unsafe {
            mds_ble_host_on_fragment(self.handle, peer_id, bytes.as_ptr(), bytes.len());
        }
    }

    pub fn on_ready_to_write(&self, peer_id: u64) {
        unsafe {
            mds_ble_host_on_ready_to_write(self.handle, peer_id);
        }
    }

    pub fn on_adapter_state(&self, state: BleAdapterState) {
        unsafe {
            mds_ble_host_on_adapter_state(self.handle, state as u8);
        }
    }

    pub fn on_scan_stopped(&self, reason: BleScanStopReason) {
        unsafe {
            mds_ble_host_on_scan_stopped(self.handle, reason as u8);
        }
    }

    pub fn on_advertising_failed(&self, reason: BleAdvertisingFailReason) {
        unsafe {
            mds_ble_host_on_advertising_failed(self.handle, reason as u8);
        }
    }

    pub fn status_json(&self) -> String {
        let ptr = unsafe { mds_ble_host_status_json(self.handle) };
        take_swift_string(ptr)
    }
}

impl Drop for SwiftHostEngine {
    fn drop(&mut self) {
        unsafe {
            mds_ble_host_free(self.handle);
        }
    }
}

pub struct SwiftClientEngine {
    handle: *mut MdsBleClientOpaque,
    _ctx: Box<BridgeContext>,
}

unsafe impl Send for SwiftClientEngine {}

impl SwiftClientEngine {
    pub fn new(
        backend: Arc<dyn BlePlatformBackend>,
        topology: BleTopology,
        seed: u64,
        on_output: impl FnMut(String) + Send + 'static,
        on_event: impl FnMut(String) + Send + 'static,
    ) -> Option<Self> {
        let initial_state = backend.adapter_state();
        let mut ctx = Box::new(BridgeContext {
            backend,
            on_output: Mutex::new(Box::new(on_output)),
            on_event: Mutex::new(Box::new(on_event)),
        });
        let raw_ctx = (&mut *ctx as *mut BridgeContext) as *mut c_void;
        let handle = unsafe {
            mds_ble_client_new(
                raw_ctx,
                topology as u8,
                seed,
                Some(cb_start_advertising),
                Some(cb_stop_advertising),
                Some(cb_start_scanning),
                Some(cb_stop_scanning),
                Some(cb_open_link),
                Some(cb_close_link),
                Some(cb_write_fragment),
                Some(cb_negotiated_mtu),
                Some(cb_on_output_json),
                Some(cb_on_event_json),
            )
        };
        if handle.is_null() {
            return None;
        }
        unsafe {
            mds_ble_client_on_adapter_state(handle, initial_state as u8);
        }
        Some(Self { handle, _ctx: ctx })
    }

    pub fn start_discovery(&self, code: &str, display_name: Option<&str>) -> Result<(), i32> {
        let c_code = CString::new(code).map_err(|_| -1)?;
        let c_name = match display_name {
            Some(s) => Some(CString::new(s).map_err(|_| -1)?),
            None => None,
        };
        let rc = unsafe {
            mds_ble_client_start_discovery(
                self.handle,
                c_code.as_ptr(),
                c_name.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            )
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn stop_discovery(&self) {
        unsafe {
            mds_ble_client_stop_discovery(self.handle);
        }
    }

    pub fn join(&self, code: &str, name: &str, target_peer_id: u64) -> Result<(), i32> {
        let c_code = CString::new(code).map_err(|_| -1)?;
        let c_name = CString::new(name).map_err(|_| -1)?;
        let rc = unsafe {
            mds_ble_client_join(self.handle, c_code.as_ptr(), c_name.as_ptr(), target_peer_id)
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn set_ready(&self, ready: bool) {
        unsafe {
            mds_ble_client_set_ready(self.handle, u8::from(ready));
        }
    }

    pub fn leave(&self) {
        unsafe {
            mds_ble_client_leave(self.handle);
        }
    }

    pub fn attempt_reconnect(&self) -> bool {
        unsafe { mds_ble_client_attempt_reconnect(self.handle) != 0 }
    }

    pub fn step(&self) {
        unsafe {
            mds_ble_client_step(self.handle);
        }
    }

    pub fn on_discover(&self, peer_id: u64, meta_bytes: &[u8]) {
        unsafe {
            mds_ble_client_on_discover(self.handle, peer_id, meta_bytes.as_ptr(), meta_bytes.len());
        }
    }

    pub fn on_connect(&self, peer_id: u64) {
        unsafe {
            mds_ble_client_on_connect(self.handle, peer_id);
        }
    }

    pub fn on_disconnect(&self, peer_id: u64, explicit: bool) {
        unsafe {
            mds_ble_client_on_disconnect(self.handle, peer_id, u8::from(explicit));
        }
    }

    pub fn on_fragment(&self, peer_id: u64, bytes: &[u8]) {
        unsafe {
            mds_ble_client_on_fragment(self.handle, peer_id, bytes.as_ptr(), bytes.len());
        }
    }

    pub fn on_ready_to_write(&self) {
        unsafe {
            mds_ble_client_on_ready_to_write(self.handle);
        }
    }

    pub fn on_adapter_state(&self, state: BleAdapterState) {
        unsafe {
            mds_ble_client_on_adapter_state(self.handle, state as u8);
        }
    }

    pub fn on_scan_stopped(&self, reason: BleScanStopReason) {
        unsafe {
            mds_ble_client_on_scan_stopped(self.handle, reason as u8);
        }
    }

    pub fn on_advertising_failed(&self, reason: BleAdvertisingFailReason) {
        unsafe {
            mds_ble_client_on_advertising_failed(self.handle, reason as u8);
        }
    }

    pub fn status_json(&self) -> String {
        let ptr = unsafe { mds_ble_client_status_json(self.handle) };
        take_swift_string(ptr)
    }
}

impl Drop for SwiftClientEngine {
    fn drop(&mut self) {
        unsafe {
            mds_ble_client_free(self.handle);
        }
    }
}

fn take_swift_string(ptr: *mut c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let out = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .unwrap_or("")
        .to_owned();
    unsafe {
        mds_ble_free_string(ptr);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID, CHAR_ROOM_META_UUID};

    #[test]
    fn ffi_uuid_and_meta_match_adr_0030_vectors() {
        assert_eq!(
            service_uuid("000123", BleTopology::HostPeripheral).as_deref(),
            Some("467848c2-dd42-5f58-85de-272d459be0a8")
        );
        assert_eq!(
            service_uuid("000123", BleTopology::HostCentral).as_deref(),
            Some("62f03fd8-efd6-524f-8fd0-b07be0ebba21")
        );
        assert_eq!(characteristic_uuid(0).as_deref(), Some(CHAR_ROOM_META_UUID));
        assert_eq!(
            characteristic_uuid(1).as_deref(),
            Some(CHAR_CLIENT_TO_HOST_UUID)
        );
        assert_eq!(
            characteristic_uuid(2).as_deref(),
            Some(CHAR_HOST_TO_CLIENT_UUID)
        );

        let meta = encode_room_meta(BleTopology::HostCentral, "Linux AX210").unwrap();
        let (topo, name) = decode_room_meta(&meta).unwrap();
        assert_eq!(topo, BleTopology::HostCentral);
        assert_eq!(name, "Linux AX210");
    }

    struct StubBackend {
        closed: Mutex<Vec<u64>>,
    }

    impl BlePlatformBackend for StubBackend {
        fn adapter_state(&self) -> BleAdapterState { BleAdapterState::PoweredOn }
        fn can_actively_disconnect_peer(&self) -> bool { true }
        fn start_advertising(&self, _u: &str, _m: &[u8]) -> bool { true }
        fn stop_advertising(&self) {}
        fn start_scanning(&self, _u: &str) -> bool { true }
        fn stop_scanning(&self) {}
        fn open_link(&self, _p: u64) -> bool { true }
        fn close_link(&self, p: u64) { self.closed.lock().unwrap().push(p); }
        fn write_fragment(&self, _p: u64, _f: &[u8]) -> BleWriteResult { BleWriteResult::Accepted }
        fn negotiated_mtu_payload(&self, _p: u64) -> i32 { 244 }
        fn shutdown(&self) {}
    }

    #[test]
    fn client_disconnect_before_link_up_clears_pending_join_and_closes_late_connect() {
        let backend = Arc::new(StubBackend { closed: Mutex::new(Vec::new()) });
        let outputs = Arc::new(Mutex::new(Vec::<String>::new()));
        let o_clone = Arc::clone(&outputs);
        let client = SwiftClientEngine::new(
            backend.clone(),
            BleTopology::HostPeripheral,
            0x594,
            move |j| o_clone.lock().unwrap().push(j),
            |_| {},
        )
        .expect("client created");
        client.start_discovery("000123", None).unwrap();
        let meta = encode_room_meta(BleTopology::HostPeripheral, "H").unwrap();
        client.on_discover(42, &meta);
        client.join("000123", "M", 42).unwrap();
        assert!(client.status_json().contains("\"stage\":\"entry\""));

        // 别的对端断链与连接不影响 42 的 pendingJoin。
        client.on_disconnect(43, false);
        assert!(outputs.lock().unwrap().is_empty());
        client.on_connect(43);
        assert!(backend.closed.lock().unwrap().contains(&43));
        assert!(client.status_json().contains("\"stage\":\"entry\""));

        // 目标对端 42 建链失败断链：报 joinFailed，清 pendingJoin。
        client.on_disconnect(42, false);
        assert_eq!(
            outputs.lock().unwrap().iter().filter(|s| s.contains("joinFailed")).count(),
            1
        );
        // 迟到连接被关闭，绝不续接入房。
        client.on_connect(42);
        assert!(client.status_json().contains("\"stage\":\"entry\""));
        assert!(backend.closed.lock().unwrap().contains(&42));
        assert_eq!(
            outputs.lock().unwrap().iter().filter(|s| s.contains("joinFailed")).count(),
            1
        );
    }
}
