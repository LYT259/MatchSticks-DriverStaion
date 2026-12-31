//! Linux BlueZ D-Bus backend using pure-Rust `zbus` (MIT) over the system bus.
//!
//! Zero GPL `libbluetooth`, zero `libdbus-1` C linkage (ADR-0030 §3).
//! - Peripheral mode exports `ObjectManager` + `GattService1` + `GattCharacteristic1` + `LEAdvertisement1`
//!   and enforces per-device `AcquireNotify` seqpacket socketpair unicast (never broadcasting over
//!   global `PropertiesChanged`, preventing cross-member `resumeToken` leakage).
//! - Central mode uses `Adapter1.SetDiscoveryFilter` + `StartDiscovery` + `Device1.Connect` +
//!   `GattCharacteristic1` (`ReadValue` / `WriteValue` / `StartNotify`) and watches `Connected` drops.

use crate::{
    clamp_att_mtu_to_payload, BleAdapterState, BleGattRole, BlePlatformBackend, BlePlatformEvent,
    BleProbeReport, BleRole, BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use async_io::Async;
use futures_lite::StreamExt;
use std::collections::HashMap;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use zbus::fdo::ObjectManager;
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{interface, Connection, Proxy};

type ManagedObjects = HashMap<OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>>;

const BLUEZ_DEST: &str = "org.bluez";

// ============================================================================
// Probe (read-only BlueZ + D-Bus policy inspection, rootless)
// ============================================================================

fn detect_bluez_version() -> Option<String> {
    for bin in [
        "bluetoothd",
        "/usr/libexec/bluetooth/bluetoothd",
        "/usr/lib/bluetooth/bluetoothd",
        "/usr/sbin/bluetoothd",
    ] {
        if let Ok(out) = Command::new(bin).arg("--version").output() {
            if out.status.success() {
                let text = String::from_utf8_lossy(&out.stdout).trim().to_owned();
                if !text.is_empty() {
                    return Some(text);
                }
            }
        }
    }
    None
}

fn check_dbus_policy_note() -> (bool, String) {
    for path in [
        "/etc/dbus-1/system.d/org.ghfrc.matchsticks-ble.conf",
        "/usr/share/dbus-1/system.d/org.ghfrc.matchsticks-ble.conf",
    ] {
        if std::path::Path::new(path).exists() {
            return (true, format!("drop-in policy present: {path}"));
        }
    }
    for path in [
        "/usr/share/dbus-1/system.d/bluetooth.conf",
        "/etc/dbus-1/system.d/bluetooth.conf",
    ] {
        if let Ok(text) = std::fs::read_to_string(path) {
            if text.contains("<allow send_destination=\"org.bluez\"/>")
                && text.contains("org.bluez.GattCharacteristic1")
                && text.contains("org.bluez.LEAdvertisement1")
            {
                return (
                    true,
                    format!("system {path} allows non-root org.bluez calls and root daemon callbacks"),
                );
            }
            if text.contains("<deny send_destination=\"org.bluez\"/>") {
                return (
                    false,
                    format!(
                        "{path} denies default send_destination=org.bluez; install packaging/org.ghfrc.matchsticks-ble.conf (rootless drop-in)"
                    ),
                );
            }
        }
    }
    (
        false,
        "could not verify bluetooth.conf policy; install packaging/org.ghfrc.matchsticks-ble.conf if RegisterApplication returns AccessDenied".to_owned(),
    )
}

pub fn probe() -> BleProbeReport {
    let bluez_version = detect_bluez_version();
    let (policy_ok, policy_note) = check_dbus_policy_note();
    let probe_res: Result<(String, String, bool, bool, bool, u8), String> =
        async_io::block_on(async {
            let conn = Connection::system()
                .await
                .map_err(|e| format!("system D-Bus connect failed: {e}"))?;
            let root = Proxy::new(&conn, BLUEZ_DEST, "/", "org.freedesktop.DBus.ObjectManager")
                .await
                .map_err(|e| format!("ObjectManager proxy failed: {e}"))?;
            let objects: ManagedObjects = root
                .call("GetManagedObjects", &())
                .await
                .map_err(|e| format!("GetManagedObjects failed: {e}"))?;

            for (path, ifaces) in &objects {
                if let Some(adapter) = ifaces.get("org.bluez.Adapter1") {
                    let powered = adapter
                        .get("Powered")
                        .and_then(|v| bool::try_from(v.clone()).ok())
                        .unwrap_or(false);
                    let addr = adapter
                        .get("Address")
                        .and_then(|v| String::try_from(v.clone()).ok())
                        .unwrap_or_default();
                    let alias = adapter
                        .get("Alias")
                        .or_else(|| adapter.get("Name"))
                        .and_then(|v| String::try_from(v.clone()).ok())
                        .unwrap_or_else(|| path.to_string());
                    let roles: Vec<String> = adapter
                        .get("Roles")
                        .and_then(|v| Vec::<String>::try_from(v.clone()).ok())
                        .unwrap_or_default();
                    let has_central = roles.is_empty() || roles.iter().any(|r| r == "central");
                    let has_peripheral = roles.iter().any(|r| r == "peripheral")
                        && ifaces.contains_key("org.bluez.GattManager1")
                        && ifaces.contains_key("org.bluez.LEAdvertisingManager1");
                    let supported_instances = ifaces
                        .get("org.bluez.LEAdvertisingManager1")
                        .and_then(|m| m.get("SupportedInstances"))
                        .and_then(|v| u8::try_from(v.clone()).ok())
                        .unwrap_or(0);
                    return Ok((
                        alias,
                        addr,
                        powered,
                        has_central,
                        has_peripheral,
                        supported_instances,
                    ));
                }
            }
            Err("no org.bluez.Adapter1 found".to_owned())
        });

    match probe_res {
        Ok((alias, addr, powered, has_central, has_peripheral, instances)) => {
            let state = if powered {
                BleAdapterState::PoweredOn
            } else {
                BleAdapterState::PoweredOff
            };
            let periph_ready = powered && has_peripheral && policy_ok;
            let central_ready = powered && has_central;
            BleProbeReport {
                platform: "linux".to_owned(),
                backend: "zbus 5 (pure-Rust D-Bus → BlueZ)".to_owned(),
                adapter_state: state,
                adapter_name: Some(alias),
                adapter_address: Some(addr),
                supports_central: has_central,
                supports_peripheral: has_peripheral,
                supports_unicast_notify: has_peripheral,
                can_host_direction_a: periph_ready,
                can_join_direction_a: central_ready,
                can_host_direction_b: central_ready,
                can_join_direction_b: periph_ready,
                bluez_version,
                dbus_policy_note: Some(policy_note),
                gpl_libraries_linked: vec![],
                detail: format!("BlueZ SupportedInstances={instances}, non-root D-Bus ready"),
            }
        }
        Err(err) => BleProbeReport {
            platform: "linux".to_owned(),
            backend: "zbus 5 (pure-Rust D-Bus → BlueZ)".to_owned(),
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
            bluez_version,
            dbus_policy_note: Some(policy_note),
            gpl_libraries_linked: vec![],
            detail: err,
        },
    }
}

// ============================================================================
// Shared state between sync BlePlatformBackend methods and async BlueZ actor
// ============================================================================

struct PerDeviceNotifyPipe {
    fd: Arc<OwnedFd>,
    mtu_payload: i32,
    watching_writable: bool,
}

struct CentralPeer {
    device_path: String,
    write_char_path: String,
    notify_char_path: String,
    mtu_payload: i32,
    in_flight_write: bool,
    connected: bool,
}

struct SharedState {
    adapter_state: BleAdapterState,
    // Peripheral per-device state (device object path <-> peer_id)
    device_to_peer: HashMap<String, u64>,
    notify_pipes: HashMap<u64, PerDeviceNotifyPipe>,
    // Central peer state
    central_peers: HashMap<u64, CentralPeer>,
    central_path_to_peer: HashMap<String, u64>,
}

enum ActorCmd {
    StartAdvertising {
        service_uuid: String,
        meta_bytes: Vec<u8>,
        reply: Sender<bool>,
    },
    StopAdvertising {
        reply: Sender<()>,
    },
    StartScanning {
        service_uuid: String,
        reply: Sender<bool>,
    },
    StopScanning {
        reply: Sender<()>,
    },
    OpenLink {
        peer_id: u64,
        reply: Sender<bool>,
    },
    CloseLink {
        peer_id: u64,
    },
    CentralWrite {
        peer_id: u64,
        bytes: Vec<u8>,
    },
    WatchPipeWritable {
        peer_id: u64,
        fd: Arc<OwnedFd>,
    },
    Shutdown,
}

// ============================================================================
// BlueZ GATT Server D-Bus Interfaces (Peripheral mode)
// ============================================================================

struct MdsGattService {
    uuid: String,
}

#[interface(name = "org.bluez.GattService1")]
impl MdsGattService {
    #[zbus(property, name = "UUID")]
    fn uuid(&self) -> String {
        self.uuid.clone()
    }

    #[zbus(property)]
    fn primary(&self) -> bool {
        true
    }
}

struct MdsRoomMetaChar {
    service_path: OwnedObjectPath,
    meta: Arc<Mutex<Vec<u8>>>,
}

#[interface(name = "org.bluez.GattCharacteristic1")]
impl MdsRoomMetaChar {
    #[zbus(property, name = "UUID")]
    fn uuid(&self) -> String {
        CHAR_ROOM_META_UUID.to_owned()
    }

    #[zbus(property)]
    fn service(&self) -> OwnedObjectPath {
        self.service_path.clone()
    }

    #[zbus(property)]
    fn flags(&self) -> Vec<String> {
        vec!["read".to_owned()]
    }

    fn read_value(&self, options: HashMap<String, OwnedValue>) -> zbus::fdo::Result<Vec<u8>> {
        let offset = options
            .get("offset")
            .and_then(|v| u16::try_from(v.clone()).ok())
            .unwrap_or(0) as usize;
        let guard = self.meta.lock().unwrap();
        if offset > guard.len() {
            return Ok(vec![]);
        }
        Ok(guard[offset..].to_vec())
    }
}

struct MdsInboundWriteChar {
    uuid: String,
    service_path: OwnedObjectPath,
    shared: Arc<Mutex<SharedState>>,
    next_peer_id: Arc<AtomicU64>,
    events: Sender<BlePlatformEvent>,
}

#[interface(name = "org.bluez.GattCharacteristic1")]
impl MdsInboundWriteChar {
    #[zbus(property, name = "UUID")]
    fn uuid(&self) -> String {
        self.uuid.clone()
    }

    #[zbus(property)]
    fn service(&self) -> OwnedObjectPath {
        self.service_path.clone()
    }

    #[zbus(property)]
    fn flags(&self) -> Vec<String> {
        vec!["write".to_owned(), "write-without-response".to_owned()]
    }

    fn write_value(
        &self,
        value: Vec<u8>,
        options: HashMap<String, OwnedValue>,
    ) -> zbus::fdo::Result<()> {
        let device_path = options
            .get("device")
            .and_then(|v| OwnedObjectPath::try_from(v.clone()).ok())
            .map(|p| p.to_string())
            .unwrap_or_else(|| "unknown-device".to_owned());

        let peer_id = {
            let mut st = self.shared.lock().unwrap();
            if let Some(&existing) = st.device_to_peer.get(&device_path) {
                existing
            } else {
                let id = self.next_peer_id.fetch_add(1, Ordering::Relaxed);
                st.device_to_peer.insert(device_path, id);
                id
            }
        };
        let _ = self.events.send(BlePlatformEvent::FragmentReceived {
            peer_id,
            bytes: value,
        });
        Ok(())
    }
}

struct MdsOutboundNotifyChar {
    uuid: String,
    service_path: OwnedObjectPath,
    shared: Arc<Mutex<SharedState>>,
    next_peer_id: Arc<AtomicU64>,
    events: Sender<BlePlatformEvent>,
}

#[interface(name = "org.bluez.GattCharacteristic1")]
impl MdsOutboundNotifyChar {
    #[zbus(property, name = "UUID")]
    fn uuid(&self) -> String {
        self.uuid.clone()
    }

    #[zbus(property)]
    fn service(&self) -> OwnedObjectPath {
        self.service_path.clone()
    }

    #[zbus(property)]
    fn flags(&self) -> Vec<String> {
        vec!["notify".to_owned()]
    }

    #[zbus(property)]
    fn notify_acquired(&self) -> bool {
        false
    }

    /// Per-device seqpacket fd unicast (ADR-0030 §1 & §8): each subscribed Central gets its own
    /// socketpair fd so `resumeToken` unicast frames can NEVER leak across BlueZ subscribers.
    fn acquire_notify(
        &self,
        options: HashMap<String, OwnedValue>,
    ) -> zbus::fdo::Result<(zbus::zvariant::OwnedFd, u16)> {
        let device_path = options
            .get("device")
            .and_then(|v| OwnedObjectPath::try_from(v.clone()).ok())
            .map(|p| p.to_string())
            .unwrap_or_else(|| "unknown-device".to_owned());
        let att_mtu = options
            .get("mtu")
            .and_then(|v| u16::try_from(v.clone()).ok())
            .unwrap_or(23);
        let mtu_payload = clamp_att_mtu_to_payload(att_mtu as usize);

        let mut fds = [-1i32; 2];
        let rc = unsafe {
            libc::socketpair(
                libc::AF_UNIX,
                libc::SOCK_SEQPACKET | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                0,
                fds.as_mut_ptr(),
            )
        };
        if rc != 0 {
            return Err(zbus::fdo::Error::Failed(format!(
                "socketpair failed: errno={}",
                std::io::Error::last_os_error()
            )));
        }

        let local_fd = Arc::new(unsafe { OwnedFd::from_raw_fd(fds[0]) });
        let bluez_fd = unsafe { OwnedFd::from_raw_fd(fds[1]) };

        let peer_id = {
            let mut st = self.shared.lock().unwrap();
            let id = if let Some(&existing) = st.device_to_peer.get(&device_path) {
                existing
            } else {
                let assigned = self.next_peer_id.fetch_add(1, Ordering::Relaxed);
                st.device_to_peer.insert(device_path.clone(), assigned);
                assigned
            };
            st.notify_pipes.insert(
                id,
                PerDeviceNotifyPipe {
                    fd: Arc::clone(&local_fd),
                    mtu_payload,
                    watching_writable: false,
                },
            );
            id
        };

        let _ = self.events.send(BlePlatformEvent::Log(format!(
            "Linux BlueZ AcquireNotify per-device unicast fd granted: peer={peer_id} device={device_path} att_mtu={att_mtu} payload={mtu_payload}B"
        )));
        let _ = self.events.send(BlePlatformEvent::PeerConnected {
            peer_id,
            mtu_payload,
        });

        // Monitor local_fd hangup (BlueZ closes its end when that specific Central disconnects or unsubscribes).
        let shared_watch = Arc::clone(&self.shared);
        let events_watch = self.events.clone();
        let fd_watch = Arc::clone(&local_fd);
        std::thread::Builder::new()
            .name(format!("mds-ble-hup-{peer_id}"))
            .spawn(move || {
                let raw = fd_watch.as_raw_fd();
                loop {
                    let mut pfd = libc::pollfd {
                        fd: raw,
                        events: libc::POLLHUP | libc::POLLERR | libc::POLLRDHUP,
                        revents: 0,
                    };
                    let n = unsafe { libc::poll(&mut pfd, 1, 250) };
                    if n < 0 {
                        let err = std::io::Error::last_os_error();
                        if err.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        }
                        break;
                    }
                    if (pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL | libc::POLLRDHUP)) != 0 {
                        let mut st = shared_watch.lock().unwrap();
                        let still_same = st
                            .notify_pipes
                            .get(&peer_id)
                            .map(|p| Arc::ptr_eq(&p.fd, &fd_watch))
                            .unwrap_or(false);
                        if still_same {
                            st.notify_pipes.remove(&peer_id);
                            drop(st);
                            let _ = events_watch.send(BlePlatformEvent::PeerDisconnected {
                                peer_id,
                                reason: "BlueZ AcquireNotify peer fd closed (POLLHUP)".to_owned(),
                            });
                        }
                        break;
                    }
                    // Exit monitor if pipe was removed by shutdown/close.
                    let active = shared_watch
                        .lock()
                        .unwrap()
                        .notify_pipes
                        .get(&peer_id)
                        .map(|p| Arc::ptr_eq(&p.fd, &fd_watch))
                        .unwrap_or(false);
                    if !active {
                        break;
                    }
                }
            })
            .ok();

        Ok((zbus::zvariant::OwnedFd::from(bluez_fd), att_mtu))
    }

    fn start_notify(&self) -> zbus::fdo::Result<()> {
        // Fail-closed: refuse global PropertiesChanged fallback to prevent cross-member unicast leaks (ADR-0030 §1).
        let _ = self.events.send(BlePlatformEvent::Log(
            "Linux BlueZ attempted legacy StartNotify instead of per-device AcquireNotify; rejecting fail-closed".to_owned(),
        ));
        Err(zbus::fdo::Error::NotSupported(
            "per-device AcquireNotify required for unicast isolation".to_owned(),
        ))
    }

    fn stop_notify(&self) -> zbus::fdo::Result<()> {
        Ok(())
    }
}

struct MdsAdvertisement {
    service_uuid: String,
    events: Sender<BlePlatformEvent>,
}

#[interface(name = "org.bluez.LEAdvertisement1")]
impl MdsAdvertisement {
    #[zbus(property, name = "Type")]
    fn adv_type(&self) -> String {
        "peripheral".to_owned()
    }

    #[zbus(property, name = "ServiceUUIDs")]
    fn service_uuids(&self) -> Vec<String> {
        vec![self.service_uuid.clone()]
    }

    fn release(&self) {
        let _ = self.events.send(BlePlatformEvent::Log(
            "Linux BlueZ LEAdvertisement1 released by daemon".to_owned(),
        ));
    }
}

// ============================================================================
// LinuxBleBackend implementation
// ============================================================================

pub struct LinuxBleBackend {
    is_peripheral: bool,
    shared: Arc<Mutex<SharedState>>,
    cmd_tx: Mutex<Option<Sender<ActorCmd>>>,
}

impl LinuxBleBackend {
    pub fn new(
        role: BleRole,
        topology: BleTopology,
        events: Sender<BlePlatformEvent>,
    ) -> Result<Arc<Self>, String> {
        let gatt_role = BleGattRole::for_session(role, topology);
        let is_peripheral = gatt_role == BleGattRole::Peripheral;
        let (outbound_uuid, inbound_uuid) = BleGattRole::characteristic_uuids(role, topology);

        let shared = Arc::new(Mutex::new(SharedState {
            adapter_state: BleAdapterState::PoweredOff,
            device_to_peer: HashMap::new(),
            notify_pipes: HashMap::new(),
            central_peers: HashMap::new(),
            central_path_to_peer: HashMap::new(),
        }));

        let (cmd_tx, cmd_rx) = mpsc::channel::<ActorCmd>();
        let (init_tx, init_rx) = mpsc::channel::<Result<BleAdapterState, String>>();

        let shared_bg = Arc::clone(&shared);
        let events_bg = events.clone();
        let out_uuid = outbound_uuid.to_owned();
        let in_uuid = inbound_uuid.to_owned();

        std::thread::Builder::new()
            .name("mds-ble-bluez".to_owned())
            .spawn(move || {
                async_io::block_on(run_bluez_actor(
                    is_peripheral,
                    out_uuid,
                    in_uuid,
                    shared_bg,
                    events_bg,
                    cmd_rx,
                    init_tx,
                ));
            })
            .map_err(|e| format!("failed to spawn BlueZ thread: {e}"))?;

        let initial_state = init_rx
            .recv_timeout(Duration::from_secs(5))
            .map_err(|_| "BlueZ initialization timed out".to_owned())??;
        shared.lock().unwrap().adapter_state = initial_state;

        Ok(Arc::new(Self {
            is_peripheral,
            shared,
            cmd_tx: Mutex::new(Some(cmd_tx)),
        }))
    }

    fn send_cmd(&self, cmd: ActorCmd) -> bool {
        if let Some(tx) = self.cmd_tx.lock().unwrap().as_ref() {
            tx.send(cmd).is_ok()
        } else {
            false
        }
    }
}

impl BlePlatformBackend for LinuxBleBackend {
    fn adapter_state(&self) -> BleAdapterState {
        self.shared.lock().unwrap().adapter_state
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        // Central can call Device1.Disconnect; Peripheral can close the per-device AcquireNotify fd.
        true
    }

    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        let (reply, rx) = mpsc::channel();
        if !self.send_cmd(ActorCmd::StartAdvertising {
            service_uuid: service_uuid.to_owned(),
            meta_bytes: meta_bytes.to_vec(),
            reply,
        }) {
            return false;
        }
        rx.recv_timeout(Duration::from_secs(5)).unwrap_or(false)
    }

    fn stop_advertising(&self) {
        let (reply, rx) = mpsc::channel();
        if self.send_cmd(ActorCmd::StopAdvertising { reply }) {
            let _ = rx.recv_timeout(Duration::from_secs(3));
        }
    }

    fn start_scanning(&self, service_uuid: &str) -> bool {
        let (reply, rx) = mpsc::channel();
        if !self.send_cmd(ActorCmd::StartScanning {
            service_uuid: service_uuid.to_owned(),
            reply,
        }) {
            return false;
        }
        rx.recv_timeout(Duration::from_secs(5)).unwrap_or(false)
    }

    fn stop_scanning(&self) {
        let (reply, rx) = mpsc::channel();
        if self.send_cmd(ActorCmd::StopScanning { reply }) {
            let _ = rx.recv_timeout(Duration::from_secs(3));
        }
    }

    fn open_link(&self, peer_id: u64) -> bool {
        let (reply, rx) = mpsc::channel();
        if !self.send_cmd(ActorCmd::OpenLink { peer_id, reply }) {
            return false;
        }
        rx.recv_timeout(Duration::from_secs(10)).unwrap_or(false)
    }

    fn close_link(&self, peer_id: u64) {
        self.send_cmd(ActorCmd::CloseLink { peer_id });
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        if self.is_peripheral {
            let fd_opt = {
                let st = self.shared.lock().unwrap();
                st.notify_pipes.get(&peer_id).map(|p| Arc::clone(&p.fd))
            };
            let Some(fd) = fd_opt else {
                return BleWriteResult::Unavailable;
            };
            let rc = unsafe {
                libc::send(
                    fd.as_raw_fd(),
                    fragment.as_ptr() as *const libc::c_void,
                    fragment.len(),
                    libc::MSG_DONTWAIT | libc::MSG_NOSIGNAL,
                )
            };
            if rc >= 0 {
                return BleWriteResult::Accepted;
            }
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::WouldBlock {
                let mut st = self.shared.lock().unwrap();
                if let Some(pipe) = st.notify_pipes.get_mut(&peer_id) {
                    if !pipe.watching_writable {
                        pipe.watching_writable = true;
                        let fd_clone = Arc::clone(&pipe.fd);
                        drop(st);
                        self.send_cmd(ActorCmd::WatchPipeWritable {
                            peer_id,
                            fd: fd_clone,
                        });
                    }
                }
                return BleWriteResult::Backpressured;
            }
            return BleWriteResult::Unavailable;
        } else {
            let mut st = self.shared.lock().unwrap();
            let Some(peer) = st.central_peers.get_mut(&peer_id) else {
                return BleWriteResult::Unavailable;
            };
            if !peer.connected {
                return BleWriteResult::Unavailable;
            }
            if peer.in_flight_write {
                return BleWriteResult::Backpressured;
            }
            peer.in_flight_write = true;
            drop(st);
            if self.send_cmd(ActorCmd::CentralWrite {
                peer_id,
                bytes: fragment.to_vec(),
            }) {
                BleWriteResult::Accepted
            } else {
                BleWriteResult::Unavailable
            }
        }
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        let st = self.shared.lock().unwrap();
        if self.is_peripheral {
            st.notify_pipes
                .get(&peer_id)
                .map(|p| p.mtu_payload)
                .unwrap_or(20)
        } else {
            st.central_peers
                .get(&peer_id)
                .map(|p| p.mtu_payload)
                .unwrap_or(20)
        }
    }

    fn shutdown(&self) {
        if let Some(tx) = self.cmd_tx.lock().unwrap().take() {
            let _ = tx.send(ActorCmd::Shutdown);
        }
    }
}

impl Drop for LinuxBleBackend {
    fn drop(&mut self) {
        self.shutdown();
    }
}

// ============================================================================
// BlueZ async actor (single-threaded over async-io)
// ============================================================================

async fn find_first_adapter(conn: &Connection) -> Result<(String, bool), String> {
    let root = Proxy::new(conn, BLUEZ_DEST, "/", "org.freedesktop.DBus.ObjectManager")
        .await
        .map_err(|e| format!("ObjectManager proxy: {e}"))?;
    let objects: ManagedObjects = root
        .call("GetManagedObjects", &())
        .await
        .map_err(|e| format!("GetManagedObjects: {e}"))?;
    for (path, ifaces) in &objects {
        if let Some(adapter) = ifaces.get("org.bluez.Adapter1") {
            let powered = adapter
                .get("Powered")
                .and_then(|v| bool::try_from(v.clone()).ok())
                .unwrap_or(false);
            return Ok((path.to_string(), powered));
        }
    }
    Err("no BlueZ adapter found".to_owned())
}

async fn run_bluez_actor(
    is_peripheral: bool,
    outbound_uuid: String,
    inbound_uuid: String,
    shared: Arc<Mutex<SharedState>>,
    events: Sender<BlePlatformEvent>,
    cmd_rx: mpsc::Receiver<ActorCmd>,
    init_tx: Sender<Result<BleAdapterState, String>>,
) {
    let conn = match Connection::system().await {
        Ok(c) => c,
        Err(e) => {
            let _ = init_tx.send(Err(format!("D-Bus system connect failed: {e}")));
            return;
        }
    };
    let (adapter_path, powered) = match find_first_adapter(&conn).await {
        Ok(v) => v,
        Err(e) => {
            let _ = init_tx.send(Err(e));
            return;
        }
    };
    let initial = if powered {
        BleAdapterState::PoweredOn
    } else {
        BleAdapterState::PoweredOff
    };
    let _ = init_tx.send(Ok(initial));
    let _ = events.send(BlePlatformEvent::Log(format!(
        "Linux BlueZ actor initialized on {adapter_path} (powered={powered}, role={})",
        if is_peripheral { "peripheral" } else { "central" }
    )));

    // Watch adapter Powered property changes in background thread via dedicated signal stream.
    {
        let conn_watch = conn.clone();
        let adapter_watch = adapter_path.clone();
        let shared_watch = Arc::clone(&shared);
        let events_watch = events.clone();
        std::thread::Builder::new()
            .name("mds-ble-bluez-props".to_owned())
            .spawn(move || {
                async_io::block_on(async move {
                    let Ok(proxy) =
                        Proxy::new(&conn_watch, BLUEZ_DEST, adapter_watch.as_str(), "org.freedesktop.DBus.Properties")
                            .await
                    else {
                        return;
                    };
                    let Ok(mut stream) = proxy.receive_signal("PropertiesChanged").await else {
                        return;
                    };
                    while let Some(msg) = stream.next().await {
                        if let Ok((iface, changed, _)) =
                            msg.body().deserialize::<(String, HashMap<String, OwnedValue>, Vec<String>)>()
                        {
                            if iface == "org.bluez.Adapter1" {
                                if let Some(val) = changed.get("Powered") {
                                    if let Ok(p) = bool::try_from(val.clone()) {
                                        let st = if p {
                                            BleAdapterState::PoweredOn
                                        } else {
                                            BleAdapterState::PoweredOff
                                        };
                                        shared_watch.lock().unwrap().adapter_state = st;
                                        let _ = events_watch
                                            .send(BlePlatformEvent::AdapterStateChanged(st));
                                    }
                                }
                            }
                        }
                    }
                });
            })
            .ok();
    }

    let next_peer_id = Arc::new(AtomicU64::new(10));
    let pid_num = std::process::id();
    let app_root = format!("/org/ghfrc/mdsble/p{pid_num}");
    let svc_path = format!("{app_root}/svc0");
    let meta_path = format!("{svc_path}/ch_meta");
    let in_path = format!("{svc_path}/ch_in");
    let out_path = format!("{svc_path}/ch_out");
    let adv_path = format!("/org/ghfrc/mdsble/adv{pid_num}");

    let mut adv_registered = false;
    let mut app_registered = false;
    let mut scanning_uuid: Option<String> = None;
    let mut discovered_devices: HashMap<String, u64> = HashMap::new();
    let mut last_scan_poll = std::time::Instant::now();

    loop {
        match cmd_rx.recv_timeout(Duration::from_millis(50)) {
            Ok(ActorCmd::StartAdvertising {
                service_uuid,
                meta_bytes,
                reply,
            }) => {
                let res: Result<(), String> = async {
                    // Clean up previous registration if any
                    if adv_registered {
                        let adv_mgr = Proxy::new(
                            &conn,
                            BLUEZ_DEST,
                            adapter_path.as_str(),
                            "org.bluez.LEAdvertisingManager1",
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                        let p = ObjectPath::try_from(adv_path.as_str()).map_err(|e| e.to_string())?;
                        let _: Result<(), _> = adv_mgr.call("UnregisterAdvertisement", &(p,)).await;
                        let _ = conn.object_server().remove::<MdsAdvertisement, _>(adv_path.as_str()).await;
                        adv_registered = false;
                    }
                    if app_registered {
                        let gatt_mgr = Proxy::new(
                            &conn,
                            BLUEZ_DEST,
                            adapter_path.as_str(),
                            "org.bluez.GattManager1",
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                        let p = ObjectPath::try_from(app_root.as_str()).map_err(|e| e.to_string())?;
                        let _: Result<(), _> = gatt_mgr.call("UnregisterApplication", &(p,)).await;
                        let _ = conn.object_server().remove::<MdsOutboundNotifyChar, _>(out_path.as_str()).await;
                        let _ = conn.object_server().remove::<MdsInboundWriteChar, _>(in_path.as_str()).await;
                        let _ = conn.object_server().remove::<MdsRoomMetaChar, _>(meta_path.as_str()).await;
                        let _ = conn.object_server().remove::<MdsGattService, _>(svc_path.as_str()).await;
                        let _ = conn.object_server().remove::<ObjectManager, _>(app_root.as_str()).await;
                        app_registered = false;
                    }

                    let server = conn.object_server();
                    let svc_obj_path = OwnedObjectPath::try_from(svc_path.clone()).map_err(|e| e.to_string())?;
                    server.at(app_root.as_str(), ObjectManager).await.map_err(|e| e.to_string())?;
                    server
                        .at(svc_path.as_str(), MdsGattService { uuid: service_uuid.clone() })
                        .await
                        .map_err(|e| e.to_string())?;
                    server
                        .at(
                            meta_path.as_str(),
                            MdsRoomMetaChar {
                                service_path: svc_obj_path.clone(),
                                meta: Arc::new(Mutex::new(meta_bytes)),
                            },
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                    server
                        .at(
                            in_path.as_str(),
                            MdsInboundWriteChar {
                                uuid: inbound_uuid.clone(),
                                service_path: svc_obj_path.clone(),
                                shared: Arc::clone(&shared),
                                next_peer_id: Arc::clone(&next_peer_id),
                                events: events.clone(),
                            },
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                    server
                        .at(
                            out_path.as_str(),
                            MdsOutboundNotifyChar {
                                uuid: outbound_uuid.clone(),
                                service_path: svc_obj_path,
                                shared: Arc::clone(&shared),
                                next_peer_id: Arc::clone(&next_peer_id),
                                events: events.clone(),
                            },
                        )
                        .await
                        .map_err(|e| e.to_string())?;

                    let gatt_mgr = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        adapter_path.as_str(),
                        "org.bluez.GattManager1",
                    )
                    .await
                    .map_err(|e| e.to_string())?;
                    let empty_opts: HashMap<&str, Value<'_>> = HashMap::new();
                    let root_op = ObjectPath::try_from(app_root.as_str()).map_err(|e| e.to_string())?;
                    gatt_mgr
                        .call::<_, _, ()>("RegisterApplication", &(root_op, &empty_opts))
                        .await
                        .map_err(|e| format!("RegisterApplication failed: {e}"))?;
                    app_registered = true;

                    server
                        .at(
                            adv_path.as_str(),
                            MdsAdvertisement {
                                service_uuid: service_uuid.clone(),
                                events: events.clone(),
                            },
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                    let adv_mgr = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        adapter_path.as_str(),
                        "org.bluez.LEAdvertisingManager1",
                    )
                    .await
                    .map_err(|e| e.to_string())?;
                    let adv_op = ObjectPath::try_from(adv_path.as_str()).map_err(|e| e.to_string())?;
                    adv_mgr
                        .call::<_, _, ()>("RegisterAdvertisement", &(adv_op, &empty_opts))
                        .await
                        .map_err(|e| format!("RegisterAdvertisement failed: {e}"))?;
                    adv_registered = true;
                    let _ = events.send(BlePlatformEvent::Log(format!(
                        "Linux BlueZ GATT Application + LEAdvertisement registered for {service_uuid}"
                    )));
                    Ok(())
                }
                .await;

                match res {
                    Ok(()) => {
                        let _ = reply.send(true);
                    }
                    Err(e) => {
                        let _ = events.send(BlePlatformEvent::Log(format!("Linux StartAdvertising error: {e}")));
                        let _ = reply.send(false);
                    }
                }
            }
            Ok(ActorCmd::StopAdvertising { reply }) => {
                // Stop BLE advertisement only; keep the GATT Application registered so active
                // AcquireNotify fds stay alive (essential for Direction B after host connects).
                if adv_registered {
                    if let Ok(adv_mgr) = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        adapter_path.as_str(),
                        "org.bluez.LEAdvertisingManager1",
                    )
                    .await
                    {
                        if let Ok(p) = ObjectPath::try_from(adv_path.as_str()) {
                            let _: Result<(), _> = adv_mgr.call("UnregisterAdvertisement", &(p,)).await;
                        }
                    }
                    let _ = conn.object_server().remove::<MdsAdvertisement, _>(adv_path.as_str()).await;
                    adv_registered = false;
                }
                let _ = reply.send(());
            }
            Ok(ActorCmd::StartScanning { service_uuid, reply }) => {
                discovered_devices.clear();
                let res: Result<(), String> = async {
                    let adapter = Proxy::new(&conn, BLUEZ_DEST, adapter_path.as_str(), "org.bluez.Adapter1")
                        .await
                        .map_err(|e| e.to_string())?;
                    let mut filter: HashMap<&str, Value<'_>> = HashMap::new();
                    filter.insert("Transport", Value::from("le"));
                    filter.insert("UUIDs", Value::from(vec![service_uuid.as_str()]));
                    filter.insert("DuplicateData", Value::from(true));
                    let _: Result<(), _> = adapter.call("SetDiscoveryFilter", &(filter,)).await;
                    let start_res: Result<(), _> = adapter.call("StartDiscovery", &()).await;
                    if let Err(e) = start_res {
                        let msg = e.to_string();
                        if !msg.contains("InProgress") {
                            return Err(format!("StartDiscovery failed: {msg}"));
                        }
                    }
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => {
                        scanning_uuid = Some(service_uuid.to_ascii_lowercase());
                        let _ = events.send(BlePlatformEvent::Log(format!(
                            "Linux BlueZ LE discovery started for {service_uuid}"
                        )));
                        let _ = reply.send(true);
                    }
                    Err(e) => {
                        let _ = events.send(BlePlatformEvent::Log(format!("Linux StartScanning error: {e}")));
                        let _ = reply.send(false);
                    }
                }
            }
            Ok(ActorCmd::StopScanning { reply }) => {
                scanning_uuid = None;
                if let Ok(adapter) = Proxy::new(&conn, BLUEZ_DEST, adapter_path.as_str(), "org.bluez.Adapter1").await {
                    let _: Result<(), _> = adapter.call("StopDiscovery", &()).await;
                }
                let _ = reply.send(());
            }
            Ok(ActorCmd::OpenLink { peer_id, reply }) => {
                let peer_info = {
                    let st = shared.lock().unwrap();
                    st.central_peers.get(&peer_id).map(|p| {
                        (
                            p.device_path.clone(),
                            p.notify_char_path.clone(),
                            p.mtu_payload,
                        )
                    })
                };
                let Some((dev_path, notify_path, mtu_payload)) = peer_info else {
                    let _ = reply.send(false);
                    continue;
                };
                let res: Result<(), String> = async {
                    let notify_proxy = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        notify_path.as_str(),
                        "org.bluez.GattCharacteristic1",
                    )
                    .await
                    .map_err(|e| e.to_string())?;
                    notify_proxy
                        .call::<_, _, ()>("StartNotify", &())
                        .await
                        .map_err(|e| format!("StartNotify failed: {e}"))?;
                    Ok(())
                }
                .await;

                if let Err(e) = res {
                    let _ = events.send(BlePlatformEvent::Log(format!(
                        "Linux OpenLink peer={peer_id} failed: {e}"
                    )));
                    let _ = reply.send(false);
                    continue;
                }

                // Spawn dedicated signal watcher for incoming Notify Value + Device1 Connected=false.
                let conn_sig = conn.clone();
                let dev_sig = dev_path.clone();
                let notify_sig = notify_path.clone();
                let shared_sig = Arc::clone(&shared);
                let events_sig = events.clone();
                std::thread::Builder::new()
                    .name(format!("mds-ble-notify-{peer_id}"))
                    .spawn(move || {
                        async_io::block_on(async move {
                            let Ok(n_props) = Proxy::new(
                                &conn_sig,
                                BLUEZ_DEST,
                                notify_sig.as_str(),
                                "org.freedesktop.DBus.Properties",
                            )
                            .await
                            else {
                                return;
                            };
                            let Ok(d_props) = Proxy::new(
                                &conn_sig,
                                BLUEZ_DEST,
                                dev_sig.as_str(),
                                "org.freedesktop.DBus.Properties",
                            )
                            .await
                            else {
                                return;
                            };
                            let Ok(mut n_stream) = n_props.receive_signal("PropertiesChanged").await else {
                                return;
                            };
                            let Ok(mut d_stream) = d_props.receive_signal("PropertiesChanged").await else {
                                return;
                            };

                            // Run device disconnect monitor on sibling task via futures_lite::future::race
                            let dev_events = events_sig.clone();
                            let dev_shared = Arc::clone(&shared_sig);
                            let dev_fut = async {
                                while let Some(msg) = d_stream.next().await {
                                    if let Ok((iface, changed, _)) = msg
                                        .body()
                                        .deserialize::<(String, HashMap<String, OwnedValue>, Vec<String>)>(
                                        )
                                    {
                                        if iface == "org.bluez.Device1" {
                                            if let Some(val) = changed.get("Connected") {
                                                if let Ok(false) = bool::try_from(val.clone()) {
                                                    if let Some(p) =
                                                        dev_shared.lock().unwrap().central_peers.get_mut(&peer_id)
                                                    {
                                                        p.connected = false;
                                                    }
                                                    let _ = dev_events.send(
                                                        BlePlatformEvent::PeerDisconnected {
                                                            peer_id,
                                                            reason: "BlueZ Device1 Connected=false".to_owned(),
                                                        },
                                                    );
                                                    break;
                                                }
                                            }
                                        }
                                    }
                                }
                            };

                            let notify_fut = async {
                                while let Some(msg) = n_stream.next().await {
                                    if let Ok((iface, changed, _)) = msg
                                        .body()
                                        .deserialize::<(String, HashMap<String, OwnedValue>, Vec<String>)>(
                                        )
                                    {
                                        if iface == "org.bluez.GattCharacteristic1" {
                                            if let Some(val) = changed.get("Value") {
                                                if let Ok(bytes) = Vec::<u8>::try_from(val.clone()) {
                                                    let _ = events_sig.send(
                                                        BlePlatformEvent::FragmentReceived {
                                                            peer_id,
                                                            bytes,
                                                        },
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                            };

                            futures_lite::future::race(dev_fut, notify_fut).await;
                        });
                    })
                    .ok();

                let _ = events.send(BlePlatformEvent::PeerConnected {
                    peer_id,
                    mtu_payload,
                });
                let _ = reply.send(true);
            }
            Ok(ActorCmd::CloseLink { peer_id }) => {
                if is_peripheral {
                    let removed = shared.lock().unwrap().notify_pipes.remove(&peer_id);
                    drop(removed);
                } else {
                    let dev_opt = {
                        let mut st = shared.lock().unwrap();
                        if let Some(peer) = st.central_peers.remove(&peer_id) {
                            st.central_path_to_peer.remove(&peer.device_path);
                            Some((peer.device_path, peer.notify_char_path))
                        } else {
                            None
                        }
                    };
                    // #602：与 Windows（close/teardown 清 reported）和 macOS（断链清 metaDelivered）一致，
                    // 本地关链后允许同一扫描会话后续广播重新触发发现上报；不依赖周期性重播报。
                    discovered_devices.retain(|_, pid| *pid != peer_id);
                    if let Some((dev_path, notify_path)) = dev_opt {
                        if let Ok(np) = Proxy::new(
                            &conn,
                            BLUEZ_DEST,
                            notify_path.as_str(),
                            "org.bluez.GattCharacteristic1",
                        )
                        .await
                        {
                            let _: Result<(), _> = np.call("StopNotify", &()).await;
                        }
                        if let Ok(dp) =
                            Proxy::new(&conn, BLUEZ_DEST, dev_path.as_str(), "org.bluez.Device1").await
                        {
                            let _: Result<(), _> = dp.call("Disconnect", &()).await;
                        }
                    }
                }
            }
            Ok(ActorCmd::CentralWrite { peer_id, bytes }) => {
                let write_path = {
                    let st = shared.lock().unwrap();
                    st.central_peers
                        .get(&peer_id)
                        .map(|p| p.write_char_path.clone())
                };
                if let Some(wp) = write_path {
                    let res: Result<(), String> = async {
                        let ch = Proxy::new(
                            &conn,
                            BLUEZ_DEST,
                            wp.as_str(),
                            "org.bluez.GattCharacteristic1",
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                        let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
                        opts.insert("type", Value::from("request"));
                        ch.call::<_, _, ()>("WriteValue", &(bytes, opts))
                            .await
                            .map_err(|e| e.to_string())
                    }
                    .await;

                    let mut st = shared.lock().unwrap();
                    if let Some(p) = st.central_peers.get_mut(&peer_id) {
                        p.in_flight_write = false;
                        if res.is_err() {
                            p.connected = false;
                        }
                    }
                    drop(st);
                    match res {
                        Ok(()) => {
                            let _ = events.send(BlePlatformEvent::ReadyToWrite { peer_id });
                        }
                        Err(e) => {
                            let _ = events.send(BlePlatformEvent::PeerDisconnected {
                                peer_id,
                                reason: format!("BlueZ WriteValue failed: {e}"),
                            });
                        }
                    }
                }
            }
            Ok(ActorCmd::WatchPipeWritable { peer_id, fd }) => {
                let shared_w = Arc::clone(&shared);
                let events_w = events.clone();
                std::thread::Builder::new()
                    .name(format!("mds-ble-wready-{peer_id}"))
                    .spawn(move || {
                        async_io::block_on(async move {
                            if let Ok(async_fd) = Async::new(fd) {
                                let _ = async_fd.writable().await;
                                let _ = async_fd.into_inner();
                            }
                            if let Some(pipe) = shared_w.lock().unwrap().notify_pipes.get_mut(&peer_id) {
                                pipe.watching_writable = false;
                            }
                            let _ = events_w.send(BlePlatformEvent::ReadyToWrite { peer_id });
                        });
                    })
                    .ok();
            }
            Ok(ActorCmd::Shutdown) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                if adv_registered {
                    if let Ok(adv_mgr) = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        adapter_path.as_str(),
                        "org.bluez.LEAdvertisingManager1",
                    )
                    .await
                    {
                        if let Ok(p) = ObjectPath::try_from(adv_path.as_str()) {
                            let _: Result<(), _> = adv_mgr.call("UnregisterAdvertisement", &(p,)).await;
                        }
                    }
                }
                if app_registered {
                    if let Ok(gatt_mgr) = Proxy::new(
                        &conn,
                        BLUEZ_DEST,
                        adapter_path.as_str(),
                        "org.bluez.GattManager1",
                    )
                    .await
                    {
                        if let Ok(p) = ObjectPath::try_from(app_root.as_str()) {
                            let _: Result<(), _> = gatt_mgr.call("UnregisterApplication", &(p,)).await;
                        }
                    }
                }
                if scanning_uuid.is_some() {
                    if let Ok(adapter) =
                        Proxy::new(&conn, BLUEZ_DEST, adapter_path.as_str(), "org.bluez.Adapter1").await
                    {
                        let _: Result<(), _> = adapter.call("StopDiscovery", &()).await;
                    }
                }
                // Disconnect any open central links cleanly
                let open_devs: Vec<String> = {
                    let mut st = shared.lock().unwrap();
                    st.notify_pipes.clear();
                    st.central_peers
                        .drain()
                        .map(|(_, p)| p.device_path)
                        .collect()
                };
                for dev_path in open_devs {
                    if let Ok(dp) =
                        Proxy::new(&conn, BLUEZ_DEST, dev_path.as_str(), "org.bluez.Device1").await
                    {
                        let _: Result<(), _> = dp.call("Disconnect", &()).await;
                    }
                }
                break;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }

        // Periodic Central discovery poll while scanning
        if let Some(ref target_uuid) = scanning_uuid {
            if last_scan_poll.elapsed() >= Duration::from_millis(150) {
                last_scan_poll = std::time::Instant::now();
                poll_bluez_discovery(
                    &conn,
                    &adapter_path,
                    target_uuid,
                    &outbound_uuid,
                    &inbound_uuid,
                    &shared,
                    &next_peer_id,
                    &mut discovered_devices,
                    &events,
                )
                .await;
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn poll_bluez_discovery(
    conn: &Connection,
    adapter_path: &str,
    target_uuid_lower: &str,
    outbound_uuid: &str,
    inbound_uuid: &str,
    shared: &Arc<Mutex<SharedState>>,
    next_peer_id: &Arc<AtomicU64>,
    discovered_devices: &mut HashMap<String, u64>,
    events: &Sender<BlePlatformEvent>,
) {
    let Ok(root) = Proxy::new(conn, BLUEZ_DEST, "/", "org.freedesktop.DBus.ObjectManager").await else {
        return;
    };
    let Ok(objects) = root.call::<_, _, ManagedObjects>("GetManagedObjects", &()).await else {
        return;
    };

    let mut matching: Vec<(String, Option<i16>)> = Vec::new();
    for (path, ifaces) in &objects {
        let path_str = path.to_string();
        if !path_str.starts_with(adapter_path) || discovered_devices.contains_key(&path_str) {
            continue;
        }
        let Some(dev) = ifaces.get("org.bluez.Device1") else {
            continue;
        };
        let uuids: Vec<String> = dev
            .get("UUIDs")
            .and_then(|v| Vec::<String>::try_from(v.clone()).ok())
            .unwrap_or_default();
        if uuids
            .iter()
            .any(|u| u.to_ascii_lowercase() == target_uuid_lower)
        {
            let rssi = dev
                .get("RSSI")
                .and_then(|v| i16::try_from(v.clone()).ok());
            matching.push((path_str, rssi));
        }
    }

    for (dev_path, rssi) in matching {
        let peer_id = next_peer_id.fetch_add(1, Ordering::Relaxed);
        discovered_devices.insert(dev_path.clone(), peer_id);
        let _ = events.send(BlePlatformEvent::Log(format!(
            "Linux BlueZ matched device {dev_path} (peer={peer_id}, rssi={rssi:?}), connecting to resolve GATT & RoomMeta"
        )));

        let Ok(dev_proxy) = Proxy::new(conn, BLUEZ_DEST, dev_path.as_str(), "org.bluez.Device1").await else {
            continue;
        };
        // Best-effort LE-only bearer selection for dual-mode peers (e.g. macOS):
        // 1) If already connected, never call Device1.Connect() again (BlueZ would open the second/BR-EDR bearer).
        // 2) Try BlueZ 5.80+ experimental PreferredBearer="le" / Bearer.LE1.Connect() before Device1.Connect().
        let already_connected = dev_proxy
            .get_property::<bool>("Connected")
            .await
            .unwrap_or(false);
        if !already_connected {
            let _: Result<(), _> = dev_proxy.set_property("PreferredBearer", "le").await;
            let le_connected = if let Ok(le_bearer) =
                Proxy::new(conn, BLUEZ_DEST, dev_path.as_str(), "org.bluez.Bearer.LE1").await
            {
                le_bearer.call::<_, _, ()>("Connect", &()).await.is_ok()
            } else {
                false
            };
            if !le_connected {
                if let Err(e) = dev_proxy.call::<_, _, ()>("Connect", &()).await {
                    let msg = e.to_string();
                    if !msg.contains("AlreadyConnected") {
                        let _ = events.send(BlePlatformEvent::Log(format!(
                            "Linux BlueZ Connect({dev_path}) failed: {msg}"
                        )));
                        discovered_devices.remove(&dev_path);
                        continue;
                    }
                }
            }
        }

        // Wait up to 6s for ServicesResolved
        let mut resolved = false;
        for _ in 0..60 {
            if let Ok(r) = dev_proxy.get_property::<bool>("ServicesResolved").await {
                if r {
                    resolved = true;
                    break;
                }
            }
            async_io::Timer::after(Duration::from_millis(100)).await;
        }
        if !resolved {
            let _ = events.send(BlePlatformEvent::Log(format!(
                "Linux BlueZ ServicesResolved timed out for {dev_path}"
            )));
            let _: Result<(), _> = dev_proxy.call("Disconnect", &()).await;
            discovered_devices.remove(&dev_path);
            continue;
        }

        // Re-fetch objects to locate the 3 characteristics under dev_path
        let Ok(updated) = root.call::<_, _, ManagedObjects>("GetManagedObjects", &()).await else {
            continue;
        };
        let mut meta_char: Option<String> = None;
        let mut write_char: Option<String> = None;
        let mut notify_char: Option<String> = None;
        let mut att_mtu: usize = 23;

        for (obj_path, ifaces) in &updated {
            let s = obj_path.to_string();
            if !s.starts_with(&dev_path) {
                continue;
            }
            let Some(ch) = ifaces.get("org.bluez.GattCharacteristic1") else {
                continue;
            };
            let uuid = ch
                .get("UUID")
                .and_then(|v| String::try_from(v.clone()).ok())
                .unwrap_or_default()
                .to_ascii_lowercase();
            if let Some(m) = ch.get("MTU").and_then(|v| u16::try_from(v.clone()).ok()) {
                att_mtu = att_mtu.max(m as usize);
            }
            if uuid == CHAR_ROOM_META_UUID {
                meta_char = Some(s);
            } else if uuid == outbound_uuid {
                write_char = Some(s);
            } else if uuid == inbound_uuid {
                notify_char = Some(s);
            }
        }

        let (Some(meta_p), Some(write_p), Some(notify_p)) = (meta_char, write_char, notify_char) else {
            let _ = events.send(BlePlatformEvent::Log(format!(
                "Linux BlueZ missing expected GATT characteristics on {dev_path}"
            )));
            let _: Result<(), _> = dev_proxy.call("Disconnect", &()).await;
            discovered_devices.remove(&dev_path);
            continue;
        };

        let Ok(meta_proxy) =
            Proxy::new(conn, BLUEZ_DEST, meta_p.as_str(), "org.bluez.GattCharacteristic1").await
        else {
            continue;
        };
        let empty: HashMap<&str, Value<'_>> = HashMap::new();
        let Ok(meta_bytes) = meta_proxy.call::<_, _, Vec<u8>>("ReadValue", &(empty,)).await else {
            let _ = events.send(BlePlatformEvent::Log(format!(
                "Linux BlueZ ReadValue(RoomMeta) failed on {dev_path}"
            )));
            let _: Result<(), _> = dev_proxy.call("Disconnect", &()).await;
            discovered_devices.remove(&dev_path);
            continue;
        };

        let mtu_payload = clamp_att_mtu_to_payload(att_mtu);
        {
            let mut st = shared.lock().unwrap();
            st.central_path_to_peer.insert(dev_path.clone(), peer_id);
            st.central_peers.insert(
                peer_id,
                CentralPeer {
                    device_path: dev_path.clone(),
                    write_char_path: write_p,
                    notify_char_path: notify_p,
                    mtu_payload,
                    in_flight_write: false,
                    connected: true,
                },
            );
        }
        let _ = events.send(BlePlatformEvent::Log(format!(
            "Linux BlueZ read RoomMeta ({}B) from peer={peer_id} att_mtu={att_mtu} payload={mtu_payload}B",
            meta_bytes.len()
        )));
        let _ = events.send(BlePlatformEvent::PeerDiscovered {
            peer_id,
            meta_bytes,
            rssi,
        });
    }
}
