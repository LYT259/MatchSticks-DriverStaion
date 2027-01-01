//! Linux BlueZ D-Bus backend using pure-Rust `zbus` (MIT) over the system bus.
//!
//! Zero GPL `libbluetooth`, zero `libdbus-1` C linkage (ADR-0030 §3).
//! - Peripheral mode exports `ObjectManager` + `GattService1` + `GattCharacteristic1` + `LEAdvertisement1`
//!   and enforces per-device `AcquireNotify` seqpacket socketpair unicast (never broadcasting over
//!   global `PropertiesChanged`, preventing cross-member `resumeToken` leakage).
//! - Central mode uses `Adapter1.SetDiscoveryFilter` + `StartDiscovery` + `Device1.Connect` +
//!   `GattCharacteristic1` (`ReadValue` / `WriteValue` / `StartNotify`) and watches `Connected` drops.

use crate::platform::linux_att::{
    is_bredr_connect_error, DirectAttError, DirectLeAttHandles, LinuxLeAttLink, LinuxLeAttSession,
};
use crate::{
    clamp_att_mtu_to_payload, BleAdapterState, BleGattRole, BlePlatformBackend, BlePlatformEvent,
    BleProbeReport, BleRole, BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use async_io::Async;
use futures_lite::StreamExt;
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::pin::Pin;
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use zbus::fdo::ObjectManager;
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{interface, Connection, MatchRule, MessageStream, Proxy};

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

enum CentralPeerTransport {
    BluezDbus {
        write_char_path: String,
        notify_char_path: String,
        mtu_payload: i32,
        in_flight_write: bool,
    },
    DirectLeAtt {
        link: Arc<LinuxLeAttLink>,
    },
}

struct CentralPeer {
    device_path: String,
    connected: bool,
    transport: CentralPeerTransport,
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
    /// Live D-Bus InterfacesAdded / PropertiesChanged hint for Central discovery.
    DiscoveryHint {
        device_path: String,
    },
    /// Background bounded connect + GATT resolution worker completion.
    ConnectCompleted {
        generation: u64,
        device_path: String,
        rssi: Option<i16>,
        outcome: ConnectResolveOutcome,
        direct_session: Option<LinuxLeAttSession>,
    },
    /// Unsolicited Device1 Connected=false observed on an open Central peer.
    PeerLinkDropped {
        peer_id: u64,
        device_path: String,
    },
    Shutdown {
        reply: Sender<()>,
    },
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
        let actor_cmd_tx = cmd_tx.clone();

        std::thread::Builder::new()
            .name("mds-ble-bluez".to_owned())
            .spawn(move || {
                async_io::block_on(run_bluez_actor(
                    is_peripheral,
                    out_uuid,
                    in_uuid,
                    shared_bg,
                    events_bg,
                    actor_cmd_tx,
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
            let direct_link = {
                let mut st = self.shared.lock().unwrap();
                let Some(peer) = st.central_peers.get_mut(&peer_id) else {
                    return BleWriteResult::Unavailable;
                };
                if !peer.connected {
                    return BleWriteResult::Unavailable;
                }
                match &mut peer.transport {
                    CentralPeerTransport::DirectLeAtt { link } => Some(Arc::clone(link)),
                    CentralPeerTransport::BluezDbus {
                        in_flight_write, ..
                    } => {
                        if *in_flight_write {
                            return BleWriteResult::Backpressured;
                        }
                        *in_flight_write = true;
                        None
                    }
                }
            };
            if let Some(link) = direct_link {
                return link.write_fragment(fragment);
            }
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
                .map(|p| match &p.transport {
                    CentralPeerTransport::BluezDbus { mtu_payload, .. } => *mtu_payload,
                    CentralPeerTransport::DirectLeAtt { link } => link.negotiated_mtu_payload(),
                })
                .unwrap_or(20)
        }
    }

    fn shutdown(&self) {
        if let Some(tx) = self.cmd_tx.lock().unwrap().take() {
            let (reply, rx) = mpsc::channel();
            if tx.send(ActorCmd::Shutdown { reply }).is_ok() {
                let _ = rx.recv_timeout(Duration::from_secs(3));
            }
        }
    }
}

impl Drop for LinuxBleBackend {
    fn drop(&mut self) {
        self.shutdown();
    }
}

// ============================================================================
// Bounded Central connect, LE bearer selection & consecutive-session UUID cache
// ============================================================================

/// Tunable timeouts & backoff bounds for Linux BlueZ Central discovery and connect (#683).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CentralConnectConfig {
    pub preferred_bearer_timeout: Duration,
    pub connect_timeout: Duration,
    pub services_resolved_timeout: Duration,
    pub resolve_poll_interval: Duration,
    pub gatt_settle_grace: Duration,
    pub gatt_read_timeout: Duration,
    pub cleanup_timeout: Duration,
    pub discovery_op_timeout: Duration,
    pub retry_base_backoff: Duration,
    pub retry_max_backoff: Duration,
    pub max_evict_per_scan: usize,
    pub evict_budget: Duration,
}

impl Default for CentralConnectConfig {
    fn default() -> Self {
        Self {
            preferred_bearer_timeout: Duration::from_secs(1),
            connect_timeout: Duration::from_secs(6),
            services_resolved_timeout: Duration::from_secs(6),
            resolve_poll_interval: Duration::from_millis(50),
            gatt_settle_grace: Duration::from_millis(600),
            gatt_read_timeout: Duration::from_secs(3),
            cleanup_timeout: Duration::from_secs(2),
            discovery_op_timeout: Duration::from_secs(2),
            retry_base_backoff: Duration::from_millis(400),
            retry_max_backoff: Duration::from_secs(3),
            max_evict_per_scan: 64,
            evict_budget: Duration::from_secs(2),
        }
    }
}

/// Classified BlueZ D-Bus call outcome so experimental-API absence falls back cleanly while
/// genuine timeouts, cancellations, and RF errors abort & recover instead of hanging.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BluezCallError {
    /// Interface / method / property is unavailable on this BlueZ build/config (e.g. non-experimental 5.85).
    UnsupportedApi(String),
    /// Device or bearer is already connected (`org.bluez.Error.AlreadyConnected`).
    AlreadyConnected,
    /// BlueZ reports an overlapping operation (`org.bluez.Error.InProgress`).
    InProgress(String),
    /// Bounded client-side timeout expired before BlueZ replied.
    TimedOut,
    /// Cancelled by upper layer (`StopScanning` / `Shutdown` / scan generation superseded).
    Cancelled,
    /// Other BlueZ / D-Bus / RF error.
    Failed(String),
}

impl BluezCallError {
    pub fn describe(&self) -> String {
        match self {
            Self::UnsupportedApi(m) => format!("unsupported API: {m}"),
            Self::AlreadyConnected => "AlreadyConnected".to_owned(),
            Self::InProgress(m) => format!("InProgress: {m}"),
            Self::TimedOut => "timed out".to_owned(),
            Self::Cancelled => "cancelled".to_owned(),
            Self::Failed(m) => m.clone(),
        }
    }
}

pub fn classify_dbus_error(msg: &str, api_fallback_eligible: bool) -> BluezCallError {
    if msg.contains("AlreadyConnected") {
        return BluezCallError::AlreadyConnected;
    }
    if msg.contains("InProgress") {
        return BluezCallError::InProgress(msg.to_owned());
    }
    if api_fallback_eligible
        && (msg.contains("UnknownMethod")
            || msg.contains("UnknownInterface")
            || msg.contains("UnknownProperty")
            || msg.contains("UnknownObject")
            || msg.contains("NotSupported")
            || msg.contains("InvalidArgs")
            || msg.contains("AlreadyExists")
            || msg.contains("No such property")
            || msg.contains("No such interface")
            || msg.contains("No such method"))
    {
        return BluezCallError::UnsupportedApi(msg.to_owned());
    }
    BluezCallError::Failed(msg.to_owned())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BoundedWaitError {
    TimedOut,
    Cancelled,
}

async fn wait_cancelled(cancel: &AtomicBool) {
    while !cancel.load(Ordering::Acquire) {
        async_io::Timer::after(Duration::from_millis(20)).await;
    }
}

async fn run_bounded<T, F: Future<Output = T>>(
    timeout: Duration,
    cancel: Option<&AtomicBool>,
    fut: F,
) -> Result<T, BoundedWaitError> {
    if let Some(flag) = cancel {
        if flag.load(Ordering::Acquire) {
            return Err(BoundedWaitError::Cancelled);
        }
        let abort_fut = futures_lite::future::race(
            async {
                async_io::Timer::after(timeout).await;
                BoundedWaitError::TimedOut
            },
            async {
                wait_cancelled(flag).await;
                BoundedWaitError::Cancelled
            },
        );
        futures_lite::future::race(async { Ok(fut.await) }, async { Err(abort_fut.await) }).await
    } else {
        futures_lite::future::race(async { Ok(fut.await) }, async {
            async_io::Timer::after(timeout).await;
            Err(BoundedWaitError::TimedOut)
        })
        .await
    }
}

async fn sleep_bounded(duration: Duration, cancel: &AtomicBool) -> bool {
    if cancel.load(Ordering::Acquire) {
        return false;
    }
    futures_lite::future::race(
        async {
            async_io::Timer::after(duration).await;
            true
        },
        async {
            wait_cancelled(cancel).await;
            false
        },
    )
    .await
}

/// Snapshot of a BlueZ `org.bluez.Device1` object used by discovery matching and LE connect logic.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BluezDeviceSnapshot {
    pub path: String,
    pub address: String,
    pub address_type: String,
    pub uuids: Vec<String>,
    pub service_data_uuids: Vec<String>,
    pub rssi: Option<i16>,
    pub connected: bool,
    pub paired: bool,
    pub bonded: bool,
    pub trusted: bool,
    pub services_resolved: bool,
    pub has_le_bearer_iface: bool,
}

impl BluezDeviceSnapshot {
    /// True when this BlueZ device entry is temporary/unpaired (`!Paired && !Bonded && !Trusted`),
    /// meaning `Adapter1.RemoveDevice` can safely evict stale UUID/GATT/dual-mode cache without
    /// disturbing any user-paired Bluetooth accessory.
    pub fn is_ephemeral_unpaired(&self) -> bool {
        !self.paired && !self.bonded && !self.trusted
    }

    /// True if either advertised `UUIDs` or `ServiceData` keys match `target_uuid_lower`.
    pub fn matches_service_uuid(&self, target_uuid_lower: &str) -> bool {
        self.uuids
            .iter()
            .chain(self.service_data_uuids.iter())
            .any(|u| u.eq_ignore_ascii_case(target_uuid_lower))
    }

    fn from_device_props(
        path: String,
        dev: &HashMap<String, OwnedValue>,
        has_le_bearer_iface: bool,
    ) -> Self {
        let address = dev
            .get("Address")
            .and_then(|v| String::try_from(v.clone()).ok())
            .unwrap_or_default();
        let address_type = dev
            .get("AddressType")
            .and_then(|v| String::try_from(v.clone()).ok())
            .unwrap_or_default()
            .to_ascii_lowercase();
        let uuids = dev
            .get("UUIDs")
            .and_then(|v| Vec::<String>::try_from(v.clone()).ok())
            .unwrap_or_default();
        let service_data_uuids = dev
            .get("ServiceData")
            .and_then(|v| HashMap::<String, OwnedValue>::try_from(v.clone()).ok())
            .map(|m| m.into_keys().collect())
            .unwrap_or_default();
        let rssi = dev
            .get("RSSI")
            .and_then(|v| i16::try_from(v.clone()).ok());
        let connected = dev
            .get("Connected")
            .and_then(|v| bool::try_from(v.clone()).ok())
            .unwrap_or(false);
        let paired = dev
            .get("Paired")
            .and_then(|v| bool::try_from(v.clone()).ok())
            .unwrap_or(false);
        let bonded = dev
            .get("Bonded")
            .and_then(|v| bool::try_from(v.clone()).ok())
            .unwrap_or(false);
        let trusted = dev
            .get("Trusted")
            .and_then(|v| bool::try_from(v.clone()).ok())
            .unwrap_or(false);
        let services_resolved = dev
            .get("ServicesResolved")
            .and_then(|v| bool::try_from(v.clone()).ok())
            .unwrap_or(false);
        Self {
            path,
            address,
            address_type,
            uuids,
            service_data_uuids,
            rssi,
            connected,
            paired,
            bonded,
            trusted,
            services_resolved,
            has_le_bearer_iface,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BluezGattServiceSnapshot {
    pub path: String,
    pub uuid: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BluezGattCharSnapshot {
    pub path: String,
    pub service_path: String,
    pub uuid: String,
    pub mtu: Option<u16>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedGattHandles {
    pub service_path: String,
    pub meta_char_path: String,
    pub write_char_path: String,
    pub notify_char_path: String,
    pub att_mtu: usize,
}

/// Strictly locate the 3 room GATT characteristics under a `GattService1` whose UUID matches
/// `target_uuid_lower`. Never mixes characteristics from an older room's cached GATT service.
pub fn resolve_target_gatt_handles(
    dev_path: &str,
    services: &[BluezGattServiceSnapshot],
    chars: &[BluezGattCharSnapshot],
    target_uuid_lower: &str,
    outbound_uuid_lower: &str,
    inbound_uuid_lower: &str,
) -> Option<ResolvedGattHandles> {
    let dev_prefix = format!("{dev_path}/");
    let matching_services: Vec<&BluezGattServiceSnapshot> = services
        .iter()
        .filter(|s| {
            s.path.starts_with(&dev_prefix) && s.uuid.eq_ignore_ascii_case(target_uuid_lower)
        })
        .collect();

    for svc in matching_services {
        let svc_prefix = format!("{}/", svc.path);
        let mut meta_char: Option<String> = None;
        let mut write_char: Option<String> = None;
        let mut notify_char: Option<String> = None;
        let mut att_mtu: usize = 23;

        for ch in chars {
            let belongs = if !ch.service_path.is_empty() {
                ch.service_path == svc.path
            } else {
                ch.path.starts_with(&svc_prefix)
            };
            if !belongs {
                continue;
            }
            if let Some(m) = ch.mtu {
                att_mtu = att_mtu.max(m as usize);
            }
            if ch.uuid.eq_ignore_ascii_case(CHAR_ROOM_META_UUID) {
                meta_char = Some(ch.path.clone());
            } else if ch.uuid.eq_ignore_ascii_case(outbound_uuid_lower) {
                write_char = Some(ch.path.clone());
            } else if ch.uuid.eq_ignore_ascii_case(inbound_uuid_lower) {
                notify_char = Some(ch.path.clone());
            }
        }

        if let (Some(meta_char_path), Some(write_char_path), Some(notify_char_path)) =
            (meta_char, write_char, notify_char)
        {
            return Some(ResolvedGattHandles {
                service_path: svc.path.clone(),
                meta_char_path,
                write_char_path,
                notify_char_path,
                att_mtu,
            });
        }
    }
    None
}

/// Pure deterministic Central scan & candidate lifecycle tracker (unit-tested without D-Bus).
#[derive(Debug, Default)]
pub struct CentralScanTracker {
    scan_generation: u64,
    scanning_uuid: Option<String>,
    discovered_devices: HashMap<String, u64>,
    connecting_devices: HashMap<String, (u64, Arc<AtomicBool>)>,
    retry_after: HashMap<String, (Instant, u32)>,
    discovery_active: bool,
    discovery_paused_for_connect: bool,
}

impl CentralScanTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn scan_generation(&self) -> u64 {
        self.scan_generation
    }

    pub fn target_uuid(&self) -> Option<&str> {
        self.scanning_uuid.as_deref()
    }

    pub fn is_scanning(&self) -> bool {
        self.scanning_uuid.is_some()
    }

    pub fn has_in_flight_connects(&self) -> bool {
        !self.connecting_devices.is_empty()
    }

    pub fn is_discovery_paused_for_connect(&self) -> bool {
        self.discovery_paused_for_connect
    }

    pub fn is_discovery_active(&self) -> bool {
        self.discovery_active
    }

    pub fn set_discovery_active(&mut self, active: bool) {
        self.discovery_active = active;
        if !active {
            self.discovery_paused_for_connect = false;
        }
    }

    pub fn mark_discovery_paused_for_connect(&mut self, paused: bool) {
        self.discovery_paused_for_connect = paused;
        if paused {
            self.discovery_active = false;
        }
    }

    /// Starts a new scan generation, clearing per-session discovery & retry tables and returning
    /// cancel flags for any in-flight connect workers from an earlier generation.
    pub fn start_scan(&mut self, service_uuid: &str) -> (u64, Vec<Arc<AtomicBool>>) {
        self.scan_generation = self.scan_generation.wrapping_add(1);
        self.scanning_uuid = Some(service_uuid.to_ascii_lowercase());
        self.discovered_devices.clear();
        self.retry_after.clear();
        self.discovery_paused_for_connect = false;
        let cancels = self
            .connecting_devices
            .drain()
            .map(|(_, (_, c))| c)
            .collect();
        (self.scan_generation, cancels)
    }

    /// Stops scanning, invalidates the current generation, and returns cancel flags for in-flight connects.
    pub fn stop_scan(&mut self) -> Vec<Arc<AtomicBool>> {
        self.scan_generation = self.scan_generation.wrapping_add(1);
        self.scanning_uuid = None;
        self.discovery_active = false;
        self.discovery_paused_for_connect = false;
        self.connecting_devices
            .drain()
            .map(|(_, (_, c))| c)
            .collect()
    }

    /// Selects bounded ephemeral unconnected cached devices to evict before a fresh scan so
    /// consecutive sessions using new 128-bit UUIDs never inherit stale BlueZ UUID/GATT/BR-EDR state.
    pub fn select_evictable_stale_devices(
        devices: &[BluezDeviceSnapshot],
        active_connected_paths: &HashSet<String>,
        max_evict: usize,
    ) -> Vec<String> {
        let mut paths: Vec<String> = devices
            .iter()
            .filter(|d| {
                !d.connected
                    && d.is_ephemeral_unpaired()
                    && !active_connected_paths.contains(&d.path)
            })
            .map(|d| d.path.clone())
            .collect();
        paths.sort();
        paths.truncate(max_evict);
        paths
    }

    /// Selects eligible connect candidates matching the active target 128-bit service UUID,
    /// ordered by strongest RSSI first.
    pub fn select_connect_candidates(
        &self,
        devices: &[BluezDeviceSnapshot],
        active_connected_paths: &HashSet<String>,
        now: Instant,
    ) -> Vec<BluezDeviceSnapshot> {
        let Some(ref target_uuid) = self.scanning_uuid else {
            return Vec::new();
        };
        let mut out: Vec<BluezDeviceSnapshot> = devices
            .iter()
            .filter(|dev| {
                dev.matches_service_uuid(target_uuid)
                    && !self.discovered_devices.contains_key(&dev.path)
                    && !self.connecting_devices.contains_key(&dev.path)
                    && !active_connected_paths.contains(&dev.path)
                    && self
                        .retry_after
                        .get(&dev.path)
                        .map(|(until, _)| now >= *until)
                        .unwrap_or(true)
            })
            .cloned()
            .collect();
        out.sort_by(|a, b| {
            let rssi_a = a.rssi.unwrap_or(i16::MIN);
            let rssi_b = b.rssi.unwrap_or(i16::MIN);
            rssi_b.cmp(&rssi_a).then_with(|| a.path.cmp(&b.path))
        });
        out
    }

    pub fn begin_connect(&mut self, dev_path: String) -> Option<(u64, Arc<AtomicBool>)> {
        self.scanning_uuid.as_ref()?;
        if self.connecting_devices.contains_key(&dev_path) {
            return None;
        }
        let gen = self.scan_generation;
        let cancel = Arc::new(AtomicBool::new(false));
        self.connecting_devices
            .insert(dev_path, (gen, Arc::clone(&cancel)));
        Some((gen, cancel))
    }

    /// Commits a resolved peer if it still belongs to the active scan generation.
    /// Returns `false` if stale (caller must disconnect the peer to avoid leaking an open link).
    pub fn finish_connect_success(
        &mut self,
        dev_path: &str,
        generation: u64,
        peer_id: u64,
    ) -> bool {
        if let Some((in_flight_gen, _)) = self.connecting_devices.get(dev_path) {
            if *in_flight_gen == generation {
                self.connecting_devices.remove(dev_path);
            }
        }
        if generation != self.scan_generation || self.scanning_uuid.is_none() {
            return false;
        }
        self.retry_after.remove(dev_path);
        self.discovered_devices.insert(dev_path.to_owned(), peer_id);
        true
    }

    pub fn finish_connect_failure(
        &mut self,
        dev_path: &str,
        generation: u64,
        now: Instant,
        base_backoff: Duration,
        max_backoff: Duration,
    ) {
        if let Some((in_flight_gen, _)) = self.connecting_devices.get(dev_path) {
            if *in_flight_gen == generation {
                self.connecting_devices.remove(dev_path);
            }
        }
        if generation != self.scan_generation || self.scanning_uuid.is_none() {
            return;
        }
        let prev_attempts = self
            .retry_after
            .get(dev_path)
            .map(|(_, attempts)| *attempts)
            .unwrap_or(0);
        let attempts = prev_attempts.saturating_add(1);
        let shift = attempts.saturating_sub(1).min(4);
        let delay = base_backoff
            .checked_mul(1u32 << shift)
            .unwrap_or(max_backoff)
            .min(max_backoff);
        self.retry_after
            .insert(dev_path.to_owned(), (now + delay, attempts));
    }

    /// Preserves #602: closing or dropping a peer clears its discovery latch so subsequent
    /// advertisements in the same scan session can rediscover and reconnect cleanly.
    pub fn on_peer_closed(&mut self, peer_id: u64, dev_path: Option<&str>) {
        self.discovered_devices.retain(|_, pid| *pid != peer_id);
        if let Some(p) = dev_path {
            self.retry_after.remove(p);
        }
    }

    pub fn should_resume_discovery(&self) -> bool {
        self.scanning_uuid.is_some()
            && self.connecting_devices.is_empty()
            && self.discovery_paused_for_connect
    }
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Abstract BlueZ Central D-Bus driver operations for deterministic unit/integration tests.
pub trait BluezCentralDriver: Send + Sync {
    fn get_device_snapshot<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<BluezDeviceSnapshot, BluezCallError>>;

    fn set_preferred_bearer<'a>(
        &'a self,
        dev_path: &'a str,
        bearer: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn connect_le_bearer<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn connect_device_le_addr<'a>(
        &'a self,
        address: &'a str,
        address_type: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn connect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn disconnect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn remove_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>>;

    fn list_gatt_objects<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(Vec<BluezGattServiceSnapshot>, Vec<BluezGattCharSnapshot>), BluezCallError>>;

    fn read_characteristic<'a>(
        &'a self,
        char_path: &'a str,
    ) -> BoxFuture<'a, Result<Vec<u8>, BluezCallError>>;

    /// Optional direct Linux kernel L2CAP LE ATT (`cid=4`) connect + GATT discovery path used when
    /// stock BlueZ lacks explicit LE-only D-Bus connect APIs (`Bearer.LE1.Connect`, `ConnectDevice`)
    /// or when dual-mode `Device1.Connect()` fails with Classic BR/EDR errors (#683).
    #[allow(clippy::too_many_arguments)]
    fn connect_direct_le_att<'a>(
        &'a self,
        _dev: &'a BluezDeviceSnapshot,
        _target_uuid_lower: &'a str,
        _outbound_uuid_lower: &'a str,
        _inbound_uuid_lower: &'a str,
        _config: &'a CentralConnectConfig,
        _cancel: &'a AtomicBool,
    ) -> BoxFuture<'a, Result<DirectLeAttHandles, BluezCallError>> {
        Box::pin(async {
            Err(BluezCallError::UnsupportedApi(
                "direct L2CAP LE ATT not configured on this driver".to_owned(),
            ))
        })
    }

    /// Drops any pending direct L2CAP LE ATT session held by the driver on cancellation or abort.
    fn discard_direct_le_att(&self) {}
}

fn resolved_peer_from_direct_att(dev_path: &str, att: DirectLeAttHandles) -> ResolvedCentralPeer {
    let mtu_payload = clamp_att_mtu_to_payload(att.att_mtu as usize);
    ResolvedCentralPeer {
        device_path: dev_path.to_owned(),
        handles: ResolvedGattHandles {
            service_path: format!(
                "{dev_path}/l2cap_att/svc_{:04x}_{:04x}",
                att.service_start, att.service_end
            ),
            meta_char_path: format!("{dev_path}/l2cap_att/char_{:04x}", att.meta_handle),
            write_char_path: format!("{dev_path}/l2cap_att/char_{:04x}", att.write_handle),
            notify_char_path: format!(
                "{dev_path}/l2cap_att/char_{:04x}_cccd_{:04x}",
                att.notify_handle, att.cccd_handle
            ),
            att_mtu: att.att_mtu as usize,
        },
        meta_bytes: att.meta_bytes,
        mtu_payload,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedCentralPeer {
    pub device_path: String,
    pub handles: ResolvedGattHandles,
    pub meta_bytes: Vec<u8>,
    pub mtu_payload: i32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnectResolveOutcome {
    Resolved(ResolvedCentralPeer),
    Cancelled,
    Failed {
        reason: String,
        aborted_disconnect: bool,
        evicted_stale_device: bool,
    },
}

async fn abort_connect_cleanup<D: BluezCentralDriver>(
    driver: &D,
    dev_path: &str,
    ephemeral_unpaired: bool,
    config: &CentralConnectConfig,
) -> (bool, bool) {
    let aborted_disconnect = run_bounded(config.cleanup_timeout, None, driver.disconnect_device(dev_path))
        .await
        .is_ok();
    let evicted_stale_device = if ephemeral_unpaired {
        run_bounded(config.cleanup_timeout, None, driver.remove_device(dev_path))
            .await
            .map(|r| r.is_ok())
            .unwrap_or(false)
    } else {
        false
    };
    (aborted_disconnect, evicted_stale_device)
}

async fn wait_for_services_resolved<D: BluezCentralDriver>(
    driver: &D,
    dev_path: &str,
    config: &CentralConnectConfig,
    cancel: &AtomicBool,
) -> Result<(), BluezCallError> {
    let deadline = Instant::now() + config.services_resolved_timeout;
    let mut saw_connected = false;
    loop {
        if cancel.load(Ordering::Acquire) {
            return Err(BluezCallError::Cancelled);
        }
        let now = Instant::now();
        if now >= deadline {
            return Err(BluezCallError::TimedOut);
        }
        let remaining = deadline.saturating_duration_since(now);
        let step_timeout = remaining.min(config.cleanup_timeout);
        match run_bounded(step_timeout, Some(cancel), driver.get_device_snapshot(dev_path)).await {
            Ok(Ok(snap)) => {
                if snap.connected {
                    saw_connected = true;
                }
                if snap.services_resolved {
                    return Ok(());
                }
                if saw_connected && !snap.connected {
                    return Err(BluezCallError::Failed(
                        "peer disconnected before ServicesResolved".to_owned(),
                    ));
                }
            }
            Ok(Err(e)) => {
                if matches!(e, BluezCallError::Cancelled) {
                    return Err(BluezCallError::Cancelled);
                }
            }
            Err(BoundedWaitError::Cancelled) => return Err(BluezCallError::Cancelled),
            Err(BoundedWaitError::TimedOut) => return Err(BluezCallError::TimedOut),
        }
        let wait_step = config
            .resolve_poll_interval
            .min(deadline.saturating_duration_since(Instant::now()));
        if wait_step.is_zero() {
            return Err(BluezCallError::TimedOut);
        }
        if !sleep_bounded(wait_step, cancel).await {
            return Err(BluezCallError::Cancelled);
        }
    }
}

async fn settle_target_gatt_handles<D: BluezCentralDriver>(
    driver: &D,
    dev_path: &str,
    target_uuid_lower: &str,
    outbound_uuid_lower: &str,
    inbound_uuid_lower: &str,
    config: &CentralConnectConfig,
    cancel: &AtomicBool,
) -> Result<(Option<ResolvedGattHandles>, bool), BluezCallError> {
    let deadline = Instant::now() + config.gatt_settle_grace;
    let mut saw_any_gatt = false;
    loop {
        if cancel.load(Ordering::Acquire) {
            return Err(BluezCallError::Cancelled);
        }
        let step_timeout = config.cleanup_timeout;
        match run_bounded(step_timeout, Some(cancel), driver.list_gatt_objects(dev_path)).await {
            Ok(Ok((services, chars))) => {
                let dev_prefix = format!("{dev_path}/");
                if services.iter().any(|s| s.path.starts_with(&dev_prefix)) {
                    saw_any_gatt = true;
                }
                if let Some(handles) = resolve_target_gatt_handles(
                    dev_path,
                    &services,
                    &chars,
                    target_uuid_lower,
                    outbound_uuid_lower,
                    inbound_uuid_lower,
                ) {
                    return Ok((Some(handles), true));
                }
            }
            Ok(Err(e)) => return Err(e),
            Err(BoundedWaitError::Cancelled) => return Err(BluezCallError::Cancelled),
            Err(BoundedWaitError::TimedOut) => return Err(BluezCallError::TimedOut),
        }
        let now = Instant::now();
        if now >= deadline {
            return Ok((None, saw_any_gatt));
        }
        let step = config
            .resolve_poll_interval
            .saturating_mul(2)
            .min(deadline.saturating_duration_since(now));
        if step.is_zero() {
            return Ok((None, saw_any_gatt));
        }
        if !sleep_bounded(step, cancel).await {
            return Err(BluezCallError::Cancelled);
        }
    }
}

/// Bounded, LE-preferring Central connect + GATT service resolution + RoomMeta read (#683).
///
/// Guarantees:
/// 1. Every BlueZ D-Bus call is strictly bounded by `config` timeouts and `cancel`.
/// 2. Dual-mode peers prefer `PreferredBearer="le"` → `Bearer.LE1.Connect()` → LE `ConnectDevice`
///    before falling back to bounded `Device1.Connect()`.
/// 3. Never calls `Device1.Connect()` on a peer that already has an active LE GATT bearer.
/// 4. Races `Device1.Connect()` against live target GATT resolution (working around BlueZ #2862
///    where `Device1.Connect()` can drop its D-Bus reply after establishing the LE fallback).
/// 5. On timeout/failure/cancellation, aborts in-flight BlueZ connect via bounded `Disconnect()`
///    and evicts stale unpaired (`!Paired && !Bonded && !Trusted`) cache entries via `RemoveDevice()`.
#[allow(clippy::too_many_arguments)]
pub async fn connect_and_resolve_central_peer<D: BluezCentralDriver>(
    driver: &D,
    dev_path: &str,
    target_uuid_lower: &str,
    outbound_uuid_lower: &str,
    inbound_uuid_lower: &str,
    config: &CentralConnectConfig,
    cancel: &AtomicBool,
    mut log_fn: impl FnMut(String),
) -> ConnectResolveOutcome {
    if cancel.load(Ordering::Acquire) {
        return ConnectResolveOutcome::Cancelled;
    }

    let initial = match run_bounded(
        config.cleanup_timeout,
        Some(cancel),
        driver.get_device_snapshot(dev_path),
    )
    .await
    {
        Ok(Ok(s)) => s,
        Ok(Err(BluezCallError::Cancelled)) | Err(BoundedWaitError::Cancelled) => {
            return ConnectResolveOutcome::Cancelled;
        }
        Ok(Err(e)) => {
            return ConnectResolveOutcome::Failed {
                reason: format!("snapshot failed for {dev_path}: {}", e.describe()),
                aborted_disconnect: false,
                evicted_stale_device: false,
            };
        }
        Err(BoundedWaitError::TimedOut) => {
            return ConnectResolveOutcome::Failed {
                reason: format!("snapshot timed out for {dev_path}"),
                aborted_disconnect: false,
                evicted_stale_device: false,
            };
        }
    };

    let ephemeral = initial.is_ephemeral_unpaired();
    let mut connected_by_us = false;
    let mut gatt_already_resolved_during_connect = false;
    let mut tried_direct_att = false;
    let can_try_direct_att = !initial.address.is_empty()
        && matches!(initial.address_type.as_str(), "public" | "random");

    if initial.connected {
        // Never call Device1.Connect() blindly when already connected: on a dual-mode peer where
        // LE is already active, BlueZ select_conn_bearer() would try to open BR/EDR instead.
        // Only if zero GATT services exist (BR/EDR-only link) do we try promoting the LE bearer.
        let (existing_handles, has_any_gatt) = match settle_target_gatt_handles(
            driver,
            dev_path,
            target_uuid_lower,
            outbound_uuid_lower,
            inbound_uuid_lower,
            config,
            cancel,
        )
        .await
        {
            Ok(v) => v,
            Err(BluezCallError::Cancelled) => return ConnectResolveOutcome::Cancelled,
            Err(_) => (None, false),
        };

        if existing_handles.is_some() {
            log_fn(format!(
                "Linux BlueZ device {dev_path} already LE-connected with target GATT service"
            ));
        } else if !has_any_gatt {
            log_fn(format!(
                "Linux BlueZ device {dev_path} connected without GATT services (dual-mode BR/EDR link?); promoting LE bearer"
            ));
            let _ = run_bounded(
                config.preferred_bearer_timeout,
                Some(cancel),
                driver.set_preferred_bearer(dev_path, "le"),
            )
            .await;
            let le_res = match run_bounded(
                config.connect_timeout,
                Some(cancel),
                driver.connect_le_bearer(dev_path),
            )
            .await
            {
                Ok(r) => r,
                Err(BoundedWaitError::TimedOut) => Err(BluezCallError::TimedOut),
                Err(BoundedWaitError::Cancelled) => Err(BluezCallError::Cancelled),
            };
            match le_res {
                Ok(()) | Err(BluezCallError::AlreadyConnected) => {
                    connected_by_us = true;
                }
                Err(BluezCallError::UnsupportedApi(_)) => {
                    // On stock non-experimental BlueZ (5.85), try direct kernel L2CAP LE ATT
                    // (cid=4) before falling back to Device1.Connect() so dual-mode BR/EDR links
                    // still open an independent LE GATT bearer cleanly (#683).
                    if can_try_direct_att {
                        match driver
                            .connect_direct_le_att(
                                &initial,
                                target_uuid_lower,
                                outbound_uuid_lower,
                                inbound_uuid_lower,
                                config,
                                cancel,
                            )
                            .await
                        {
                            Ok(att_handles) => {
                                if cancel.load(Ordering::Acquire) {
                                    driver.discard_direct_le_att();
                                    return ConnectResolveOutcome::Cancelled;
                                }
                                log_fn(format!(
                                    "Linux direct L2CAP LE ATT promoted LE bearer on {dev_path} (addr_type={}, att_mtu={}, meta={}B)",
                                    initial.address_type,
                                    att_handles.att_mtu,
                                    att_handles.meta_bytes.len()
                                ));
                                return ConnectResolveOutcome::Resolved(
                                    resolved_peer_from_direct_att(dev_path, att_handles),
                                );
                            }
                            Err(BluezCallError::UnsupportedApi(_)) => {}
                            Err(BluezCallError::Cancelled) => {
                                driver.discard_direct_le_att();
                                return ConnectResolveOutcome::Cancelled;
                            }
                            Err(e) => {
                                driver.discard_direct_le_att();
                                let (aborted_disconnect, evicted_stale_device) = if ephemeral {
                                    abort_connect_cleanup(driver, dev_path, true, config).await
                                } else {
                                    (false, false)
                                };
                                return ConnectResolveOutcome::Failed {
                                    reason: format!(
                                        "direct L2CAP LE ATT promotion failed for {dev_path}: {}",
                                        e.describe()
                                    ),
                                    aborted_disconnect,
                                    evicted_stale_device,
                                };
                            }
                        }
                    }

                    // Fallback when direct L2CAP LE ATT is unavailable on this driver/kernel:
                    // when bredr_state.connected && !le_state.connected, a single bounded
                    // Device1.Connect() selects the LE bearer.
                    let fb = match run_bounded(
                        config.connect_timeout,
                        Some(cancel),
                        driver.connect_device(dev_path),
                    )
                    .await
                    {
                        Ok(r) => r,
                        Err(BoundedWaitError::TimedOut) => Err(BluezCallError::TimedOut),
                        Err(BoundedWaitError::Cancelled) => Err(BluezCallError::Cancelled),
                    };
                    match fb {
                        Ok(()) | Err(BluezCallError::AlreadyConnected) => {
                            connected_by_us = true;
                        }
                        Err(BluezCallError::Cancelled) => {
                            if ephemeral {
                                let _ = abort_connect_cleanup(driver, dev_path, true, config).await;
                            }
                            return ConnectResolveOutcome::Cancelled;
                        }
                        Err(e) => {
                            let (aborted_disconnect, evicted_stale_device) = if ephemeral {
                                abort_connect_cleanup(driver, dev_path, true, config).await
                            } else {
                                (false, false)
                            };
                            return ConnectResolveOutcome::Failed {
                                reason: format!(
                                    "LE promotion connect failed for {dev_path}: {}",
                                    e.describe()
                                ),
                                aborted_disconnect,
                                evicted_stale_device,
                            };
                        }
                    }
                }
                Err(BluezCallError::Cancelled) => {
                    if ephemeral {
                        let _ = abort_connect_cleanup(driver, dev_path, true, config).await;
                    }
                    return ConnectResolveOutcome::Cancelled;
                }
                Err(e) => {
                    let (aborted_disconnect, evicted_stale_device) = if ephemeral {
                        abort_connect_cleanup(driver, dev_path, true, config).await
                    } else {
                        (false, false)
                    };
                    return ConnectResolveOutcome::Failed {
                        reason: format!("Bearer.LE1 promotion failed for {dev_path}: {}", e.describe()),
                        aborted_disconnect,
                        evicted_stale_device,
                    };
                }
            }
        }
    } else {
        // Fresh connect: prefer LE bearer explicitly before bounded Device1.Connect() fallback.
        match run_bounded(
            config.preferred_bearer_timeout,
            Some(cancel),
            driver.set_preferred_bearer(dev_path, "le"),
        )
        .await
        {
            Ok(Ok(())) => {
                log_fn(format!("Linux BlueZ set PreferredBearer=le on {dev_path}"));
            }
            Ok(Err(BluezCallError::UnsupportedApi(_))) => {}
            Ok(Err(BluezCallError::Cancelled)) | Err(BoundedWaitError::Cancelled) => {
                return ConnectResolveOutcome::Cancelled;
            }
            Ok(Err(e)) => {
                log_fn(format!(
                    "Linux BlueZ PreferredBearer=le ignored on {dev_path}: {}",
                    e.describe()
                ));
            }
            Err(BoundedWaitError::TimedOut) => {
                log_fn(format!(
                    "Linux BlueZ PreferredBearer=le timed out on {dev_path}; continuing"
                ));
            }
        }

        // Step 1: Try BlueZ 5.80+ experimental / 5.88+ stable Bearer.LE1.Connect() with bounded timeout.
        let mut need_fallback = false;
        let le_bearer_res = match run_bounded(
            config.connect_timeout,
            Some(cancel),
            driver.connect_le_bearer(dev_path),
        )
        .await
        {
            Ok(r) => r,
            Err(BoundedWaitError::TimedOut) => Err(BluezCallError::TimedOut),
            Err(BoundedWaitError::Cancelled) => Err(BluezCallError::Cancelled),
        };
        match le_bearer_res {
            Ok(()) | Err(BluezCallError::AlreadyConnected) => {
                connected_by_us = true;
                log_fn(format!("Linux BlueZ Bearer.LE1.Connect succeeded for {dev_path}"));
            }
            Err(BluezCallError::UnsupportedApi(_)) => {
                need_fallback = true;
            }
            Err(BluezCallError::Cancelled) => {
                let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                return ConnectResolveOutcome::Cancelled;
            }
            Err(e) => {
                // Bearer.LE1.Connect existed on this daemon and genuinely timed out or failed.
                // Do NOT fall back to dual-mode Device1.Connect() (which risks hanging on BR/EDR);
                // abort cleanly and let the scan tracker retry with backoff.
                let (aborted_disconnect, evicted_stale_device) =
                    abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                return ConnectResolveOutcome::Failed {
                    reason: format!("Bearer.LE1.Connect({dev_path}) failed: {}", e.describe()),
                    aborted_disconnect,
                    evicted_stale_device,
                };
            }
        }

        // Step 2: If Bearer.LE1.Connect is absent, try LE Adapter1.ConnectDevice(Address, AddressType)
        // when address_type is explicitly LE ("public" or "random").
        if need_fallback
            && !initial.address.is_empty()
            && matches!(initial.address_type.as_str(), "public" | "random")
        {
            let cd_res = match run_bounded(
                config.connect_timeout,
                Some(cancel),
                driver.connect_device_le_addr(&initial.address, &initial.address_type),
            )
            .await
            {
                Ok(r) => r,
                Err(BoundedWaitError::TimedOut) => Err(BluezCallError::TimedOut),
                Err(BoundedWaitError::Cancelled) => Err(BluezCallError::Cancelled),
            };
            match cd_res {
                Ok(()) | Err(BluezCallError::AlreadyConnected) => {
                    connected_by_us = true;
                    need_fallback = false;
                    log_fn(format!(
                        "Linux BlueZ Adapter1.ConnectDevice(LE {}) succeeded for {dev_path}",
                        initial.address_type
                    ));
                }
                Err(BluezCallError::UnsupportedApi(_)) => {
                    // Expected when ConnectDevice is experimental or device already exists in BlueZ.
                }
                Err(BluezCallError::Cancelled) => {
                    let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    return ConnectResolveOutcome::Cancelled;
                }
                Err(e) => {
                    let (aborted_disconnect, evicted_stale_device) =
                        abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    return ConnectResolveOutcome::Failed {
                        reason: format!("ConnectDevice({dev_path}) failed: {}", e.describe()),
                        aborted_disconnect,
                        evicted_stale_device,
                    };
                }
            }
        }

        // Step 2.5: On stock BlueZ (e.g. 5.85 without --experimental) where Bearer.LE1.Connect
        // and Adapter1.ConnectDevice are absent, open a direct non-root kernel L2CAP LE ATT
        // (cid=4, BDADDR_LE_PUBLIC / BDADDR_LE_RANDOM) connection before touching dual-mode
        // Device1.Connect() (which selects Classic BR/EDR against macOS public addresses, #683).
        if need_fallback && can_try_direct_att {
            tried_direct_att = true;
            match driver
                .connect_direct_le_att(
                    &initial,
                    target_uuid_lower,
                    outbound_uuid_lower,
                    inbound_uuid_lower,
                    config,
                    cancel,
                )
                .await
            {
                Ok(att_handles) => {
                    if cancel.load(Ordering::Acquire) {
                        driver.discard_direct_le_att();
                        return ConnectResolveOutcome::Cancelled;
                    }
                    log_fn(format!(
                        "Linux direct L2CAP LE ATT resolved {dev_path} (addr_type={}, att_mtu={}, meta={}B)",
                        initial.address_type,
                        att_handles.att_mtu,
                        att_handles.meta_bytes.len()
                    ));
                    return ConnectResolveOutcome::Resolved(resolved_peer_from_direct_att(
                        dev_path,
                        att_handles,
                    ));
                }
                Err(BluezCallError::UnsupportedApi(_)) => {
                    // Driver or kernel does not support direct L2CAP LE ATT; fall through to Step 3.
                }
                Err(BluezCallError::Cancelled) => {
                    driver.discard_direct_le_att();
                    return ConnectResolveOutcome::Cancelled;
                }
                Err(e) => {
                    driver.discard_direct_le_att();
                    let evicted_stale_device = if ephemeral {
                        run_bounded(config.cleanup_timeout, None, driver.remove_device(dev_path))
                            .await
                            .map(|r| r.is_ok())
                            .unwrap_or(false)
                    } else {
                        false
                    };
                    return ConnectResolveOutcome::Failed {
                        reason: format!(
                            "direct L2CAP LE ATT({dev_path}) failed: {}",
                            e.describe()
                        ),
                        aborted_disconnect: false,
                        evicted_stale_device,
                    };
                }
            }
        }

        // Step 3: Bounded Device1.Connect() fallback, raced against cancel AND target GATT resolution
        // (guards against BlueZ #2862 where Connect() can drop its reply after LE fallback connects).
        if need_fallback {
            enum ConnectRace {
                CallDone(Result<(), BluezCallError>),
                TargetGattReady,
                Timeout,
                Cancelled,
            }

            let call_fut = async { ConnectRace::CallDone(driver.connect_device(dev_path).await) };
            let timeout_fut = async {
                async_io::Timer::after(config.connect_timeout).await;
                ConnectRace::Timeout
            };
            let cancel_fut = async {
                wait_cancelled(cancel).await;
                ConnectRace::Cancelled
            };
            let watch_interval = config.resolve_poll_interval.saturating_mul(3).max(Duration::from_millis(15));
            let gatt_watch_fut = async {
                loop {
                    async_io::Timer::after(watch_interval).await;
                    if cancel.load(Ordering::Acquire) {
                        return ConnectRace::Cancelled;
                    }
                    if let Ok(snap) = driver.get_device_snapshot(dev_path).await {
                        if snap.connected && snap.services_resolved {
                            if let Ok((svcs, chs)) = driver.list_gatt_objects(dev_path).await {
                                if resolve_target_gatt_handles(
                                    dev_path,
                                    &svcs,
                                    &chs,
                                    target_uuid_lower,
                                    outbound_uuid_lower,
                                    inbound_uuid_lower,
                                )
                                .is_some()
                                {
                                    return ConnectRace::TargetGattReady;
                                }
                            }
                        }
                    }
                }
            };

            let race_res = futures_lite::future::race(
                futures_lite::future::race(call_fut, gatt_watch_fut),
                futures_lite::future::race(timeout_fut, cancel_fut),
            )
            .await;

            match race_res {
                ConnectRace::CallDone(Ok(()))
                | ConnectRace::CallDone(Err(BluezCallError::AlreadyConnected)) => {
                    connected_by_us = true;
                }
                ConnectRace::TargetGattReady => {
                    connected_by_us = true;
                    gatt_already_resolved_during_connect = true;
                    log_fn(format!(
                        "Linux BlueZ target GATT resolved on {dev_path} while Device1.Connect reply pending; proceeding"
                    ));
                }
                ConnectRace::Cancelled | ConnectRace::CallDone(Err(BluezCallError::Cancelled)) => {
                    let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    return ConnectResolveOutcome::Cancelled;
                }
                ConnectRace::Timeout | ConnectRace::CallDone(Err(BluezCallError::TimedOut)) => {
                    let (aborted_disconnect, evicted_stale_device) =
                        abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    return ConnectResolveOutcome::Failed {
                        reason: format!(
                            "Device1.Connect({dev_path}) timed out after {:?} (aborted_disconnect={aborted_disconnect}, evicted={evicted_stale_device})",
                            config.connect_timeout
                        ),
                        aborted_disconnect,
                        evicted_stale_device,
                    };
                }
                ConnectRace::CallDone(Err(e)) => {
                    let err_desc = e.describe();
                    if is_bredr_connect_error(&err_desc) && !tried_direct_att && can_try_direct_att {
                        log_fn(format!(
                            "Linux BlueZ Device1.Connect({dev_path}) failed with BR/EDR error ({err_desc}); retrying via direct L2CAP LE ATT"
                        ));
                        match driver
                            .connect_direct_le_att(
                                &initial,
                                target_uuid_lower,
                                outbound_uuid_lower,
                                inbound_uuid_lower,
                                config,
                                cancel,
                            )
                            .await
                        {
                            Ok(att_handles) => {
                                if cancel.load(Ordering::Acquire) {
                                    driver.discard_direct_le_att();
                                    return ConnectResolveOutcome::Cancelled;
                                }
                                return ConnectResolveOutcome::Resolved(
                                    resolved_peer_from_direct_att(dev_path, att_handles),
                                );
                            }
                            Err(BluezCallError::Cancelled) => {
                                driver.discard_direct_le_att();
                                return ConnectResolveOutcome::Cancelled;
                            }
                            Err(_) => {
                                driver.discard_direct_le_att();
                            }
                        }
                    }
                    let (aborted_disconnect, evicted_stale_device) =
                        abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    return ConnectResolveOutcome::Failed {
                        reason: format!("Device1.Connect({dev_path}) failed: {err_desc}"),
                        aborted_disconnect,
                        evicted_stale_device,
                    };
                }
            }
        }
    }

    // Wait for ServicesResolved=true (bounded, cancellable, fail-fast on disconnect).
    if !gatt_already_resolved_during_connect {
        if let Err(e) = wait_for_services_resolved(driver, dev_path, config, cancel).await {
            if matches!(e, BluezCallError::Cancelled) {
                if connected_by_us || ephemeral {
                    let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                }
                return ConnectResolveOutcome::Cancelled;
            }
            let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
                abort_connect_cleanup(driver, dev_path, ephemeral, config).await
            } else {
                (false, false)
            };
            return ConnectResolveOutcome::Failed {
                reason: format!("ServicesResolved failed for {dev_path}: {}", e.describe()),
                aborted_disconnect,
                evicted_stale_device,
            };
        }
    }

    // Locate the 3 characteristics strictly under the target 128-bit GattService1 UUID.
    let (mut handles_opt, has_any_gatt) = match settle_target_gatt_handles(
        driver,
        dev_path,
        target_uuid_lower,
        outbound_uuid_lower,
        inbound_uuid_lower,
        config,
        cancel,
    )
    .await
    {
        Ok(v) => v,
        Err(BluezCallError::Cancelled) => {
            if connected_by_us || ephemeral {
                let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
            }
            return ConnectResolveOutcome::Cancelled;
        }
        Err(e) => {
            let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
                abort_connect_cleanup(driver, dev_path, ephemeral, config).await
            } else {
                (false, false)
            };
            return ConnectResolveOutcome::Failed {
                reason: format!("GATT enumeration failed on {dev_path}: {}", e.describe()),
                aborted_disconnect,
                evicted_stale_device,
            };
        }
    };

    // Dual-mode rescue: if Device1.Connect() succeeded over BR/EDR only (zero GattService1
    // objects exported), BlueZ select_conn_bearer() selects the LE bearer on a second Connect()
    // call while bredr_state.connected == true. Try one bounded LE promotion before aborting.
    if handles_opt.is_none() && !has_any_gatt && !initial.connected {
        log_fn(format!(
            "Linux BlueZ {dev_path} connected with 0 GATT services (likely BR/EDR bearer); attempting bounded LE bearer connect"
        ));
        let promo_res = match run_bounded(
            config.connect_timeout,
            Some(cancel),
            driver.connect_device(dev_path),
        )
        .await
        {
            Ok(r) => r,
            Err(BoundedWaitError::TimedOut) => Err(BluezCallError::TimedOut),
            Err(BoundedWaitError::Cancelled) => Err(BluezCallError::Cancelled),
        };
        if matches!(promo_res, Err(BluezCallError::Cancelled)) || cancel.load(Ordering::Acquire) {
            if connected_by_us || ephemeral {
                let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
            }
            return ConnectResolveOutcome::Cancelled;
        }
        if matches!(promo_res, Ok(()) | Err(BluezCallError::AlreadyConnected)) {
            match wait_for_services_resolved(driver, dev_path, config, cancel).await {
                Ok(()) => {
                    let mut promo_cfg = *config;
                    promo_cfg.gatt_settle_grace = config.gatt_settle_grace.saturating_mul(2);
                    match settle_target_gatt_handles(
                        driver,
                        dev_path,
                        target_uuid_lower,
                        outbound_uuid_lower,
                        inbound_uuid_lower,
                        &promo_cfg,
                        cancel,
                    )
                    .await
                    {
                        Ok((h, _)) => handles_opt = h,
                        Err(BluezCallError::Cancelled) => {
                            if connected_by_us || ephemeral {
                                let _ =
                                    abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                            }
                            return ConnectResolveOutcome::Cancelled;
                        }
                        Err(_) => {}
                    }
                }
                Err(BluezCallError::Cancelled) => {
                    if connected_by_us || ephemeral {
                        let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
                    }
                    return ConnectResolveOutcome::Cancelled;
                }
                Err(_) => {}
            }
        }
    }

    let Some(handles) = handles_opt else {
        let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
            abort_connect_cleanup(driver, dev_path, ephemeral, config).await
        } else {
            (false, false)
        };
        return ConnectResolveOutcome::Failed {
            reason: format!(
                "missing target GATT service {target_uuid_lower} or required characteristics on {dev_path}"
            ),
            aborted_disconnect,
            evicted_stale_device,
        };
    };

    // Read RoomMeta with bounded timeout.
    let meta_bytes = match run_bounded(
        config.gatt_read_timeout,
        Some(cancel),
        driver.read_characteristic(&handles.meta_char_path),
    )
    .await
    {
        Ok(Ok(bytes)) if !bytes.is_empty() => bytes,
        Ok(Ok(_)) => {
            let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
                abort_connect_cleanup(driver, dev_path, ephemeral, config).await
            } else {
                (false, false)
            };
            return ConnectResolveOutcome::Failed {
                reason: format!("ReadValue(RoomMeta) returned empty payload on {dev_path}"),
                aborted_disconnect,
                evicted_stale_device,
            };
        }
        Ok(Err(BluezCallError::Cancelled)) | Err(BoundedWaitError::Cancelled) => {
            if connected_by_us || ephemeral {
                let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
            }
            return ConnectResolveOutcome::Cancelled;
        }
        Ok(Err(e)) => {
            let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
                abort_connect_cleanup(driver, dev_path, ephemeral, config).await
            } else {
                (false, false)
            };
            return ConnectResolveOutcome::Failed {
                reason: format!("ReadValue(RoomMeta) failed on {dev_path}: {}", e.describe()),
                aborted_disconnect,
                evicted_stale_device,
            };
        }
        Err(BoundedWaitError::TimedOut) => {
            let (aborted_disconnect, evicted_stale_device) = if connected_by_us || ephemeral {
                abort_connect_cleanup(driver, dev_path, ephemeral, config).await
            } else {
                (false, false)
            };
            return ConnectResolveOutcome::Failed {
                reason: format!("ReadValue(RoomMeta) timed out on {dev_path}"),
                aborted_disconnect,
                evicted_stale_device,
            };
        }
    };

    if cancel.load(Ordering::Acquire) {
        if connected_by_us {
            let _ = abort_connect_cleanup(driver, dev_path, ephemeral, config).await;
        }
        return ConnectResolveOutcome::Cancelled;
    }

    let mtu_payload = clamp_att_mtu_to_payload(handles.att_mtu);
    ConnectResolveOutcome::Resolved(ResolvedCentralPeer {
        device_path: dev_path.to_owned(),
        handles,
        meta_bytes,
        mtu_payload,
    })
}

/// Real `zbus 5` implementation of `BluezCentralDriver` over the Linux system D-Bus,
/// paired with direct kernel L2CAP LE ATT (`cid=4`) fallback for stock BlueZ 5.85 (#683).
struct ZbusCentralDriver {
    conn: Connection,
    adapter_path: String,
    log_tx: Option<Sender<BlePlatformEvent>>,
    direct_session: Mutex<Option<LinuxLeAttSession>>,
}

impl ZbusCentralDriver {
    fn new(conn: Connection, adapter_path: String, log_tx: Option<Sender<BlePlatformEvent>>) -> Self {
        Self {
            conn,
            adapter_path,
            log_tx,
            direct_session: Mutex::new(None),
        }
    }

    fn take_direct_session(&self) -> Option<LinuxLeAttSession> {
        self.direct_session.lock().unwrap().take()
    }
}

impl BluezCentralDriver for ZbusCentralDriver {
    fn get_device_snapshot<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<BluezDeviceSnapshot, BluezCallError>> {
        Box::pin(async move {
            let props_proxy = Proxy::new(
                &self.conn,
                BLUEZ_DEST,
                dev_path,
                "org.freedesktop.DBus.Properties",
            )
            .await
            .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            let dev: HashMap<String, OwnedValue> = props_proxy
                .call("GetAll", &("org.bluez.Device1",))
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            Ok(BluezDeviceSnapshot::from_device_props(
                dev_path.to_owned(),
                &dev,
                false,
            ))
        })
    }

    fn set_preferred_bearer<'a>(
        &'a self,
        dev_path: &'a str,
        bearer: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let dev_proxy = Proxy::new(&self.conn, BLUEZ_DEST, dev_path, "org.bluez.Device1")
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), true))?;
            dev_proxy
                .set_property("PreferredBearer", bearer)
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), true))
        })
    }

    fn connect_le_bearer<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let le_bearer = Proxy::new(&self.conn, BLUEZ_DEST, dev_path, "org.bluez.Bearer.LE1")
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), true))?;
            le_bearer
                .call::<_, _, ()>("Connect", &())
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), true))
        })
    }

    fn connect_device_le_addr<'a>(
        &'a self,
        address: &'a str,
        address_type: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let adapter = Proxy::new(
                &self.conn,
                BLUEZ_DEST,
                self.adapter_path.as_str(),
                "org.bluez.Adapter1",
            )
            .await
            .map_err(|e| classify_dbus_error(&e.to_string(), true))?;
            let mut props: HashMap<&str, Value<'_>> = HashMap::new();
            props.insert("Address", Value::from(address));
            props.insert("AddressType", Value::from(address_type));
            adapter
                .call::<_, _, OwnedObjectPath>("ConnectDevice", &(props,))
                .await
                .map(|_| ())
                .map_err(|e| classify_dbus_error(&e.to_string(), true))
        })
    }

    fn connect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let dev_proxy = Proxy::new(&self.conn, BLUEZ_DEST, dev_path, "org.bluez.Device1")
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            dev_proxy
                .call::<_, _, ()>("Connect", &())
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))
        })
    }

    fn disconnect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let dev_proxy = Proxy::new(&self.conn, BLUEZ_DEST, dev_path, "org.bluez.Device1")
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            dev_proxy
                .call::<_, _, ()>("Disconnect", &())
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))
        })
    }

    fn remove_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let adapter = Proxy::new(
                &self.conn,
                BLUEZ_DEST,
                self.adapter_path.as_str(),
                "org.bluez.Adapter1",
            )
            .await
            .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            let obj_path = ObjectPath::try_from(dev_path)
                .map_err(|e| BluezCallError::Failed(e.to_string()))?;
            adapter
                .call::<_, _, ()>("RemoveDevice", &(obj_path,))
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))
        })
    }

    fn list_gatt_objects<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(Vec<BluezGattServiceSnapshot>, Vec<BluezGattCharSnapshot>), BluezCallError>>
    {
        Box::pin(async move {
            let root = Proxy::new(
                &self.conn,
                BLUEZ_DEST,
                "/",
                "org.freedesktop.DBus.ObjectManager",
            )
            .await
            .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            let objects: ManagedObjects = root
                .call("GetManagedObjects", &())
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            Ok(extract_gatt_objects_for_device(&objects, dev_path))
        })
    }

    fn read_characteristic<'a>(
        &'a self,
        char_path: &'a str,
    ) -> BoxFuture<'a, Result<Vec<u8>, BluezCallError>> {
        Box::pin(async move {
            let ch_proxy = Proxy::new(
                &self.conn,
                BLUEZ_DEST,
                char_path,
                "org.bluez.GattCharacteristic1",
            )
            .await
            .map_err(|e| classify_dbus_error(&e.to_string(), false))?;
            let empty: HashMap<&str, Value<'_>> = HashMap::new();
            ch_proxy
                .call::<_, _, Vec<u8>>("ReadValue", &(empty,))
                .await
                .map_err(|e| classify_dbus_error(&e.to_string(), false))
        })
    }

    fn connect_direct_le_att<'a>(
        &'a self,
        dev: &'a BluezDeviceSnapshot,
        target_uuid_lower: &'a str,
        outbound_uuid_lower: &'a str,
        inbound_uuid_lower: &'a str,
        config: &'a CentralConnectConfig,
        cancel: &'a AtomicBool,
    ) -> BoxFuture<'a, Result<DirectLeAttHandles, BluezCallError>> {
        Box::pin(async move {
            let io_timeout = config.gatt_read_timeout.max(Duration::from_secs(3));
            let log_tx = self.log_tx.clone();
            let res = LinuxLeAttSession::connect_and_discover(
                &dev.address,
                &dev.address_type,
                target_uuid_lower,
                outbound_uuid_lower,
                inbound_uuid_lower,
                config.connect_timeout,
                io_timeout,
                cancel,
                &mut |msg| {
                    if let Some(ref tx) = log_tx {
                        let _ = tx.send(BlePlatformEvent::Log(msg));
                    }
                },
            );
            match res {
                Ok(session) => {
                    let handles = session.handles.clone();
                    *self.direct_session.lock().unwrap() = Some(session);
                    Ok(handles)
                }
                Err(DirectAttError::Unsupported(m)) => Err(BluezCallError::UnsupportedApi(m)),
                Err(DirectAttError::Cancelled) => Err(BluezCallError::Cancelled),
                Err(DirectAttError::TimedOut(_)) => Err(BluezCallError::TimedOut),
                Err(DirectAttError::Failed(m)) => Err(BluezCallError::Failed(m)),
            }
        })
    }

    fn discard_direct_le_att(&self) {
        self.direct_session.lock().unwrap().take();
    }
}

fn extract_devices_for_adapter(
    objects: &ManagedObjects,
    adapter_path: &str,
) -> Vec<BluezDeviceSnapshot> {
    let prefix = format!("{adapter_path}/");
    let mut out = Vec::new();
    for (path, ifaces) in objects {
        let path_str = path.to_string();
        if !path_str.starts_with(&prefix) {
            continue;
        }
        let Some(dev) = ifaces.get("org.bluez.Device1") else {
            continue;
        };
        let has_le_bearer = ifaces.contains_key("org.bluez.Bearer.LE1");
        out.push(BluezDeviceSnapshot::from_device_props(
            path_str,
            dev,
            has_le_bearer,
        ));
    }
    out
}

fn extract_gatt_objects_for_device(
    objects: &ManagedObjects,
    dev_path: &str,
) -> (Vec<BluezGattServiceSnapshot>, Vec<BluezGattCharSnapshot>) {
    let prefix = format!("{dev_path}/");
    let mut services = Vec::new();
    let mut chars = Vec::new();
    for (obj_path, ifaces) in objects {
        let s = obj_path.to_string();
        if !s.starts_with(&prefix) {
            continue;
        }
        if let Some(svc) = ifaces.get("org.bluez.GattService1") {
            let uuid = svc
                .get("UUID")
                .and_then(|v| String::try_from(v.clone()).ok())
                .unwrap_or_default()
                .to_ascii_lowercase();
            services.push(BluezGattServiceSnapshot { path: s.clone(), uuid });
        }
        if let Some(ch) = ifaces.get("org.bluez.GattCharacteristic1") {
            let uuid = ch
                .get("UUID")
                .and_then(|v| String::try_from(v.clone()).ok())
                .unwrap_or_default()
                .to_ascii_lowercase();
            let service_path = ch
                .get("Service")
                .and_then(|v| OwnedObjectPath::try_from(v.clone()).ok())
                .map(|p| p.to_string())
                .unwrap_or_default();
            let mtu = ch
                .get("MTU")
                .and_then(|v| u16::try_from(v.clone()).ok());
            chars.push(BluezGattCharSnapshot {
                path: s,
                service_path,
                uuid,
                mtu,
            });
        }
    }
    (services, chars)
}

async fn apply_le_discovery_filter(
    adapter: &Proxy<'_>,
    timeout: Duration,
    events: &Sender<BlePlatformEvent>,
) {
    // Use Transport="le" + DuplicateData=true without a kernel UUIDs filter so BlueZ delivers
    // fresh advertisements (including new 128-bit room UUIDs on already-cached dual-mode peers)
    // via PropertiesChanged/InterfacesAdded, while Rust matches target UUIDs in userspace (#683).
    let mut filter: HashMap<&str, Value<'_>> = HashMap::new();
    filter.insert("Transport", Value::from("le"));
    filter.insert("DuplicateData", Value::from(true));
    let res = run_bounded(
        timeout,
        None,
        adapter.call::<_, _, ()>("SetDiscoveryFilter", &(filter,)),
    )
    .await;
    if !matches!(res, Ok(Ok(()))) {
        let mut fallback: HashMap<&str, Value<'_>> = HashMap::new();
        fallback.insert("Transport", Value::from("le"));
        let fb = run_bounded(
            timeout,
            None,
            adapter.call::<_, _, ()>("SetDiscoveryFilter", &(fallback,)),
        )
        .await;
        if !matches!(fb, Ok(Ok(()))) {
            let _ = events.send(BlePlatformEvent::Log(
                "Linux BlueZ SetDiscoveryFilter(Transport=le) returned error; continuing with default discovery".to_owned(),
            ));
        }
    }
}

async fn clear_discovery_filter(adapter: &Proxy<'_>, timeout: Duration) {
    let empty: HashMap<&str, Value<'_>> = HashMap::new();
    let _ = run_bounded(
        timeout,
        None,
        adapter.call::<_, _, ()>("SetDiscoveryFilter", &(empty,)),
    )
    .await;
}

async fn start_le_discovery(
    conn: &Connection,
    adapter_path: &str,
    timeout: Duration,
    events: &Sender<BlePlatformEvent>,
) -> Result<(), String> {
    let adapter = Proxy::new(conn, BLUEZ_DEST, adapter_path, "org.bluez.Adapter1")
        .await
        .map_err(|e| e.to_string())?;
    apply_le_discovery_filter(&adapter, timeout, events).await;
    match run_bounded(timeout, None, adapter.call::<_, _, ()>("StartDiscovery", &())).await {
        Ok(Ok(())) => Ok(()),
        Ok(Err(e)) => {
            let msg = e.to_string();
            if msg.contains("InProgress") {
                Ok(())
            } else {
                Err(format!("StartDiscovery failed: {msg}"))
            }
        }
        Err(_) => Err("StartDiscovery timed out".to_owned()),
    }
}

async fn stop_le_discovery(
    conn: &Connection,
    adapter_path: &str,
    timeout: Duration,
    reset_filter: bool,
) {
    if let Ok(adapter) = Proxy::new(conn, BLUEZ_DEST, adapter_path, "org.bluez.Adapter1").await {
        let _ = run_bounded(timeout, None, adapter.call::<_, _, ()>("StopDiscovery", &())).await;
        if reset_filter {
            clear_discovery_filter(&adapter, timeout).await;
        }
    }
}

fn spawn_central_discovery_watcher(
    conn: Connection,
    adapter_path: String,
    active_scan_uuid: Arc<Mutex<Option<String>>>,
    actor_cmd_tx: Sender<ActorCmd>,
    shutdown: Arc<AtomicBool>,
) {
    std::thread::Builder::new()
        .name("mds-ble-bluez-scan-sig".to_owned())
        .spawn(move || {
            async_io::block_on(async move {
                let Ok(props_rule) = MatchRule::builder()
                    .msg_type(zbus::message::Type::Signal)
                    .sender(BLUEZ_DEST)
                    .and_then(|b| b.interface("org.freedesktop.DBus.Properties"))
                    .and_then(|b| b.member("PropertiesChanged"))
                    .and_then(|b| b.arg(0, "org.bluez.Device1"))
                    .map(|b| b.build())
                else {
                    return;
                };
                let Ok(added_rule) = MatchRule::builder()
                    .msg_type(zbus::message::Type::Signal)
                    .sender(BLUEZ_DEST)
                    .and_then(|b| b.interface("org.freedesktop.DBus.ObjectManager"))
                    .and_then(|b| b.member("InterfacesAdded"))
                    .map(|b| b.build())
                else {
                    return;
                };
                let Ok(mut props_stream) =
                    MessageStream::for_match_rule(props_rule, &conn, None).await
                else {
                    return;
                };
                let Ok(mut added_stream) =
                    MessageStream::for_match_rule(added_rule, &conn, None).await
                else {
                    return;
                };

                let dev_prefix = format!("{adapter_path}/");
                let rssi_debounce: Arc<Mutex<HashMap<String, Instant>>> =
                    Arc::new(Mutex::new(HashMap::new()));

                let props_uuid = Arc::clone(&active_scan_uuid);
                let props_tx = actor_cmd_tx.clone();
                let props_prefix = dev_prefix.clone();
                let props_debounce = Arc::clone(&rssi_debounce);
                let props_fut = async {
                    while let Some(res) = props_stream.next().await {
                        let Ok(msg) = res else {
                            continue;
                        };
                        let target_opt = props_uuid.lock().unwrap().clone();
                        let Some(target) = target_opt else {
                            continue;
                        };
                        let Some(obj_path) = msg.header().path().map(|p| p.to_string()) else {
                            continue;
                        };
                        if !obj_path.starts_with(&props_prefix) {
                            continue;
                        }
                        let Ok((iface, changed, _)) = msg.body().deserialize::<(
                            String,
                            HashMap<String, OwnedValue>,
                            Vec<String>,
                        )>() else {
                            continue;
                        };
                        if iface != "org.bluez.Device1" {
                            continue;
                        }
                        let mut urgent = false;
                        if let Some(val) = changed.get("UUIDs") {
                            if let Ok(uuids) = Vec::<String>::try_from(val.clone()) {
                                if uuids.iter().any(|u| u.eq_ignore_ascii_case(&target)) {
                                    urgent = true;
                                }
                            }
                        }
                        if !urgent {
                            if let Some(val) = changed.get("ServiceData") {
                                if let Ok(sd) =
                                    HashMap::<String, OwnedValue>::try_from(val.clone())
                                {
                                    if sd.keys().any(|u| u.eq_ignore_ascii_case(&target)) {
                                        urgent = true;
                                    }
                                }
                            }
                        }
                        if urgent {
                            let _ = props_tx.send(ActorCmd::DiscoveryHint {
                                device_path: obj_path,
                            });
                            continue;
                        }
                        if changed.contains_key("RSSI") || changed.contains_key("Discoverable") {
                            let now = Instant::now();
                            let should_hint = {
                                let mut map = props_debounce.lock().unwrap();
                                match map.get(&obj_path) {
                                    Some(&last) if now.duration_since(last) < Duration::from_millis(300) => {
                                        false
                                    }
                                    _ => {
                                        if map.len() > 256 {
                                            map.clear();
                                        }
                                        map.insert(obj_path.clone(), now);
                                        true
                                    }
                                }
                            };
                            if should_hint {
                                let _ = props_tx.send(ActorCmd::DiscoveryHint {
                                    device_path: obj_path,
                                });
                            }
                        }
                    }
                };

                let added_uuid = Arc::clone(&active_scan_uuid);
                let added_tx = actor_cmd_tx.clone();
                let added_prefix = dev_prefix;
                let added_fut = async {
                    while let Some(res) = added_stream.next().await {
                        let Ok(msg) = res else {
                            continue;
                        };
                        let target_opt = added_uuid.lock().unwrap().clone();
                        let Some(target) = target_opt else {
                            continue;
                        };
                        let Ok((obj_path, ifaces)) = msg.body().deserialize::<(
                            OwnedObjectPath,
                            HashMap<String, HashMap<String, OwnedValue>>,
                        )>() else {
                            continue;
                        };
                        let path_str = obj_path.to_string();
                        if !path_str.starts_with(&added_prefix) {
                            continue;
                        }
                        if let Some(dev) = ifaces.get("org.bluez.Device1") {
                            let snap = BluezDeviceSnapshot::from_device_props(
                                path_str.clone(),
                                dev,
                                ifaces.contains_key("org.bluez.Bearer.LE1"),
                            );
                            if snap.matches_service_uuid(&target) {
                                let _ = added_tx.send(ActorCmd::DiscoveryHint {
                                    device_path: path_str,
                                });
                            }
                        }
                    }
                };

                let stop_fut = wait_cancelled(&shutdown);
                futures_lite::future::race(
                    futures_lite::future::race(props_fut, added_fut),
                    stop_fut,
                )
                .await;
            });
        })
        .ok();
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

#[allow(clippy::too_many_arguments)]
async fn run_bluez_actor(
    is_peripheral: bool,
    outbound_uuid: String,
    inbound_uuid: String,
    shared: Arc<Mutex<SharedState>>,
    events: Sender<BlePlatformEvent>,
    actor_cmd_tx: Sender<ActorCmd>,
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

    let actor_shutdown = Arc::new(AtomicBool::new(false));
    let active_scan_uuid: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let config = CentralConnectConfig::default();

    // Watch adapter Powered property changes in background thread via dedicated signal stream.
    {
        let conn_watch = conn.clone();
        let adapter_watch = adapter_path.clone();
        let shared_watch = Arc::clone(&shared);
        let events_watch = events.clone();
        let shutdown_watch = Arc::clone(&actor_shutdown);
        std::thread::Builder::new()
            .name("mds-ble-bluez-props".to_owned())
            .spawn(move || {
                async_io::block_on(async move {
                    let Ok(proxy) = Proxy::new(
                        &conn_watch,
                        BLUEZ_DEST,
                        adapter_watch.as_str(),
                        "org.freedesktop.DBus.Properties",
                    )
                    .await
                    else {
                        return;
                    };
                    let Ok(mut stream) = proxy.receive_signal("PropertiesChanged").await else {
                        return;
                    };
                    let watch_fut = async {
                        while let Some(msg) = stream.next().await {
                            if let Ok((iface, changed, _)) = msg.body().deserialize::<(
                                String,
                                HashMap<String, OwnedValue>,
                                Vec<String>,
                            )>() {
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
                    };
                    futures_lite::future::race(watch_fut, wait_cancelled(&shutdown_watch)).await;
                });
            })
            .ok();
    }

    if !is_peripheral {
        spawn_central_discovery_watcher(
            conn.clone(),
            adapter_path.clone(),
            Arc::clone(&active_scan_uuid),
            actor_cmd_tx.clone(),
            Arc::clone(&actor_shutdown),
        );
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
    let mut tracker = CentralScanTracker::new();
    let mut last_scan_poll = Instant::now();
    let mut pending_hint_devices: HashSet<String> = HashSet::new();

    loop {
        let mut shutdown_reply: Option<Sender<()>> = None;
        match cmd_rx.recv_timeout(Duration::from_millis(50)) {
            Ok(ActorCmd::StartAdvertising {
                service_uuid,
                meta_bytes,
                reply,
            }) => {
                let res: Result<(), String> = async {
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
                if tracker.is_discovery_active() {
                    stop_le_discovery(&conn, &adapter_path, config.discovery_op_timeout, false)
                        .await;
                    tracker.set_discovery_active(false);
                }
                let (_, old_cancels) = tracker.start_scan(&service_uuid);
                for c in old_cancels {
                    c.store(true, Ordering::Release);
                }
                pending_hint_devices.clear();
                *active_scan_uuid.lock().unwrap() = Some(service_uuid.to_ascii_lowercase());

                // Bounded eviction of stale unconnected ephemeral (!Paired && !Bonded && !Trusted)
                // BlueZ device entries before starting fresh LE discovery (#683).
                let evict_count = evict_stale_ephemeral_devices(
                    &conn,
                    &adapter_path,
                    &shared,
                    &config,
                )
                .await;
                if evict_count > 0 {
                    let _ = events.send(BlePlatformEvent::Log(format!(
                        "Linux BlueZ evicted {evict_count} stale ephemeral device cache entr{} before LE scan",
                        if evict_count == 1 { "y" } else { "ies" }
                    )));
                }

                match start_le_discovery(&conn, &adapter_path, config.discovery_op_timeout, &events).await {
                    Ok(()) => {
                        tracker.set_discovery_active(true);
                        let _ = events.send(BlePlatformEvent::Log(format!(
                            "Linux BlueZ LE discovery started for {service_uuid} (Transport=le, DuplicateData=true)"
                        )));
                        let _ = reply.send(true);
                    }
                    Err(e) => {
                        let cancels = tracker.stop_scan();
                        for c in cancels {
                            c.store(true, Ordering::Release);
                        }
                        *active_scan_uuid.lock().unwrap() = None;
                        let _ = events.send(BlePlatformEvent::Log(format!("Linux StartScanning error: {e}")));
                        let _ = reply.send(false);
                    }
                }
            }
            Ok(ActorCmd::StopScanning { reply }) => {
                let cancels = tracker.stop_scan();
                for c in cancels {
                    c.store(true, Ordering::Release);
                }
                pending_hint_devices.clear();
                *active_scan_uuid.lock().unwrap() = None;
                stop_le_discovery(&conn, &adapter_path, config.discovery_op_timeout, true).await;
                let _ = reply.send(());
            }
            Ok(ActorCmd::DiscoveryHint { device_path }) => {
                if tracker.is_scanning() {
                    pending_hint_devices.insert(device_path);
                }
            }
            Ok(ActorCmd::ConnectCompleted {
                generation,
                device_path,
                rssi,
                outcome,
                direct_session,
            }) => {
                match outcome {
                    ConnectResolveOutcome::Resolved(peer) => {
                        let peer_id = next_peer_id.fetch_add(1, Ordering::Relaxed);
                        if tracker.finish_connect_success(&device_path, generation, peer_id) {
                            let peer_transport_res: Result<CentralPeerTransport, String> =
                                if let Some(session) = direct_session {
                                    let drop_cmd_tx = actor_cmd_tx.clone();
                                    LinuxLeAttLink::start(
                                        peer_id,
                                        device_path.clone(),
                                        session,
                                        events.clone(),
                                        move |pid, dp| {
                                            let _ = drop_cmd_tx.send(ActorCmd::PeerLinkDropped {
                                                peer_id: pid,
                                                device_path: dp,
                                            });
                                        },
                                        Arc::clone(&actor_shutdown),
                                    )
                                    .map(|link| CentralPeerTransport::DirectLeAtt { link })
                                } else {
                                    Ok(CentralPeerTransport::BluezDbus {
                                        write_char_path: peer.handles.write_char_path,
                                        notify_char_path: peer.handles.notify_char_path,
                                        mtu_payload: peer.mtu_payload,
                                        in_flight_write: false,
                                    })
                                };

                            match peer_transport_res {
                                Ok(transport) => {
                                    let via_label = match &transport {
                                        CentralPeerTransport::DirectLeAtt { .. } => {
                                            "direct L2CAP LE ATT"
                                        }
                                        CentralPeerTransport::BluezDbus { .. } => "BlueZ D-Bus",
                                    };
                                    {
                                        let mut st = shared.lock().unwrap();
                                        st.central_path_to_peer.insert(device_path.clone(), peer_id);
                                        st.central_peers.insert(
                                            peer_id,
                                            CentralPeer {
                                                device_path: device_path.clone(),
                                                connected: true,
                                                transport,
                                            },
                                        );
                                    }
                                    let _ = events.send(BlePlatformEvent::Log(format!(
                                        "Linux ({via_label}) read RoomMeta ({}B) from peer={peer_id} service={} att_mtu={} payload={}B",
                                        peer.meta_bytes.len(),
                                        peer.handles.service_path,
                                        peer.handles.att_mtu,
                                        peer.mtu_payload
                                    )));
                                    let _ = events.send(BlePlatformEvent::PeerDiscovered {
                                        peer_id,
                                        meta_bytes: peer.meta_bytes,
                                        rssi,
                                    });
                                }
                                Err(err) => {
                                    tracker.on_peer_closed(peer_id, Some(&device_path));
                                    let _ = events.send(BlePlatformEvent::Log(format!(
                                        "Linux L2CAP LE ATT link startup failed for {device_path}: {err}"
                                    )));
                                }
                            }
                        } else {
                            // Stale scan generation completed after StopScanning / new StartScanning:
                            // close L2CAP socket or disconnect BlueZ device so we never leak a link.
                            let _ = events.send(BlePlatformEvent::Log(format!(
                                "Linux BlueZ discarding stale connect completion for {device_path} (gen={generation}); disconnecting"
                            )));
                            if direct_session.is_some() {
                                drop(direct_session);
                            } else {
                                let conn_dc = conn.clone();
                                let dev_dc = device_path.clone();
                                let cleanup_t = config.cleanup_timeout;
                                std::thread::Builder::new()
                                    .name("mds-ble-stale-dc".to_owned())
                                    .spawn(move || {
                                        async_io::block_on(async move {
                                            if let Ok(dp) = Proxy::new(
                                                &conn_dc,
                                                BLUEZ_DEST,
                                                dev_dc.as_str(),
                                                "org.bluez.Device1",
                                            )
                                            .await
                                            {
                                                let _ = run_bounded(
                                                    cleanup_t,
                                                    None,
                                                    dp.call::<_, _, ()>("Disconnect", &()),
                                                )
                                                .await;
                                            }
                                        });
                                    })
                                    .ok();
                            }
                        }
                    }
                    ConnectResolveOutcome::Cancelled => {
                        drop(direct_session);
                        tracker.finish_connect_failure(
                            &device_path,
                            generation,
                            Instant::now(),
                            config.retry_base_backoff,
                            config.retry_max_backoff,
                        );
                    }
                    ConnectResolveOutcome::Failed {
                        reason,
                        aborted_disconnect,
                        evicted_stale_device,
                    } => {
                        drop(direct_session);
                        let _ = events.send(BlePlatformEvent::Log(format!(
                            "Linux BlueZ central connect/resolve failed for {device_path}: {reason} (aborted_disconnect={aborted_disconnect}, evicted={evicted_stale_device})"
                        )));
                        tracker.finish_connect_failure(
                            &device_path,
                            generation,
                            Instant::now(),
                            config.retry_base_backoff,
                            config.retry_max_backoff,
                        );
                    }
                }

                if tracker.should_resume_discovery() {
                    if start_le_discovery(&conn, &adapter_path, config.discovery_op_timeout, &events)
                        .await
                        .is_ok()
                    {
                        tracker.mark_discovery_paused_for_connect(false);
                        tracker.set_discovery_active(true);
                    }
                }
            }
            Ok(ActorCmd::PeerLinkDropped {
                peer_id,
                device_path,
            }) => {
                let dropped_direct = {
                    let mut st = shared.lock().unwrap();
                    if st.central_path_to_peer.get(&device_path) == Some(&peer_id) {
                        st.central_path_to_peer.remove(&device_path);
                    }
                    let is_direct = st
                        .central_peers
                        .get(&peer_id)
                        .map(|p| matches!(p.transport, CentralPeerTransport::DirectLeAtt { .. }))
                        .unwrap_or(false);
                    if is_direct {
                        st.central_peers.remove(&peer_id)
                    } else {
                        if let Some(p) = st.central_peers.get_mut(&peer_id) {
                            p.connected = false;
                        }
                        None
                    }
                };
                if let Some(CentralPeer {
                    transport: CentralPeerTransport::DirectLeAtt { link },
                    ..
                }) = dropped_direct
                {
                    link.close(false);
                }
                tracker.on_peer_closed(peer_id, Some(&device_path));
            }
            Ok(ActorCmd::OpenLink { peer_id, reply }) => {
                enum OpenTarget {
                    BluezDbus {
                        dev_path: String,
                        notify_path: String,
                        mtu_payload: i32,
                    },
                    DirectLeAtt {
                        link: Arc<LinuxLeAttLink>,
                    },
                }

                let target = {
                    let st = shared.lock().unwrap();
                    st.central_peers.get(&peer_id).map(|p| match &p.transport {
                        CentralPeerTransport::BluezDbus {
                            notify_char_path,
                            mtu_payload,
                            ..
                        } => OpenTarget::BluezDbus {
                            dev_path: p.device_path.clone(),
                            notify_path: notify_char_path.clone(),
                            mtu_payload: *mtu_payload,
                        },
                        CentralPeerTransport::DirectLeAtt { link } => OpenTarget::DirectLeAtt {
                            link: Arc::clone(link),
                        },
                    })
                };
                let Some(target) = target else {
                    let _ = reply.send(false);
                    continue;
                };

                let (dev_path, notify_path, mtu_payload) = match target {
                    OpenTarget::DirectLeAtt { link } => {
                        match link.open_and_enable_notifications(Duration::from_secs(4)) {
                            Ok(mtu_payload) => {
                                let _ = events.send(BlePlatformEvent::Log(format!(
                                    "Linux L2CAP LE ATT CCCD enabled for peer={peer_id} payload={mtu_payload}B"
                                )));
                                let _ = reply.send(true);
                            }
                            Err(e) => {
                                let _ = events.send(BlePlatformEvent::Log(format!(
                                    "Linux L2CAP LE ATT OpenLink peer={peer_id} failed: {e}"
                                )));
                                let _ = reply.send(false);
                            }
                        }
                        continue;
                    }
                    OpenTarget::BluezDbus {
                        dev_path,
                        notify_path,
                        mtu_payload,
                    } => (dev_path, notify_path, mtu_payload),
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
                    match run_bounded(
                        Duration::from_secs(4),
                        None,
                        notify_proxy.call::<_, _, ()>("StartNotify", &()),
                    )
                    .await
                    {
                        Ok(Ok(())) => Ok(()),
                        Ok(Err(e)) => Err(format!("StartNotify failed: {e}")),
                        Err(_) => Err("StartNotify timed out".to_owned()),
                    }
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
                let cmd_sig = actor_cmd_tx.clone();
                let shutdown_sig = Arc::clone(&actor_shutdown);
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

                            let dev_events = events_sig.clone();
                            let dev_shared = Arc::clone(&shared_sig);
                            let dev_cmd = cmd_sig.clone();
                            let dev_path_drop = dev_sig.clone();
                            let dev_fut = async {
                                while let Some(msg) = d_stream.next().await {
                                    if let Ok((iface, changed, _)) = msg.body().deserialize::<(
                                        String,
                                        HashMap<String, OwnedValue>,
                                        Vec<String>,
                                    )>() {
                                        if iface == "org.bluez.Device1" {
                                            if let Some(val) = changed.get("Connected") {
                                                if let Ok(false) = bool::try_from(val.clone()) {
                                                    if let Some(p) = dev_shared
                                                        .lock()
                                                        .unwrap()
                                                        .central_peers
                                                        .get_mut(&peer_id)
                                                    {
                                                        p.connected = false;
                                                    }
                                                    let _ = dev_cmd.send(ActorCmd::PeerLinkDropped {
                                                        peer_id,
                                                        device_path: dev_path_drop.clone(),
                                                    });
                                                    let _ = dev_events.send(
                                                        BlePlatformEvent::PeerDisconnected {
                                                            peer_id,
                                                            reason: "BlueZ Device1 Connected=false"
                                                                .to_owned(),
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
                                    if let Ok((iface, changed, _)) = msg.body().deserialize::<(
                                        String,
                                        HashMap<String, OwnedValue>,
                                        Vec<String>,
                                    )>() {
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

                            futures_lite::future::race(
                                futures_lite::future::race(dev_fut, notify_fut),
                                wait_cancelled(&shutdown_sig),
                            )
                            .await;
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
                    let peer_opt = {
                        let mut st = shared.lock().unwrap();
                        if let Some(peer) = st.central_peers.remove(&peer_id) {
                            st.central_path_to_peer.remove(&peer.device_path);
                            Some(peer)
                        } else {
                            None
                        }
                    };
                    // #602：与 Windows（close/teardown 清 reported）和 macOS（断链清 metaDelivered）一致，
                    // 本地关链后允许同一扫描会话后续广播重新触发发现上报；不依赖周期性重播报。
                    tracker.on_peer_closed(
                        peer_id,
                        peer_opt.as_ref().map(|p| p.device_path.as_str()),
                    );
                    if let Some(peer) = peer_opt {
                        match peer.transport {
                            CentralPeerTransport::DirectLeAtt { link } => {
                                link.close(true);
                            }
                            CentralPeerTransport::BluezDbus {
                                notify_char_path, ..
                            } => {
                                if let Ok(np) = Proxy::new(
                                    &conn,
                                    BLUEZ_DEST,
                                    notify_char_path.as_str(),
                                    "org.bluez.GattCharacteristic1",
                                )
                                .await
                                {
                                    let _ = run_bounded(
                                        config.cleanup_timeout,
                                        None,
                                        np.call::<_, _, ()>("StopNotify", &()),
                                    )
                                    .await;
                                }
                                let driver = ZbusCentralDriver::new(
                                    conn.clone(),
                                    adapter_path.clone(),
                                    None,
                                );
                                let ephemeral = run_bounded(
                                    Duration::from_millis(500),
                                    None,
                                    driver.get_device_snapshot(&peer.device_path),
                                )
                                .await
                                .ok()
                                .and_then(|r| r.ok())
                                .map(|s| s.is_ephemeral_unpaired())
                                .unwrap_or(false);
                                let _ = abort_connect_cleanup(
                                    &driver,
                                    &peer.device_path,
                                    ephemeral,
                                    &config,
                                )
                                .await;
                            }
                        }
                    }
                }
            }
            Ok(ActorCmd::CentralWrite { peer_id, bytes }) => {
                let write_path = {
                    let st = shared.lock().unwrap();
                    st.central_peers.get(&peer_id).and_then(|p| match &p.transport {
                        CentralPeerTransport::BluezDbus {
                            write_char_path, ..
                        } => Some(write_char_path.clone()),
                        CentralPeerTransport::DirectLeAtt { .. } => None,
                    })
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
                        match run_bounded(
                            Duration::from_secs(4),
                            None,
                            ch.call::<_, _, ()>("WriteValue", &(bytes, opts)),
                        )
                        .await
                        {
                            Ok(Ok(())) => Ok(()),
                            Ok(Err(e)) => Err(e.to_string()),
                            Err(_) => Err("WriteValue timed out".to_owned()),
                        }
                    }
                    .await;

                    let mut st = shared.lock().unwrap();
                    if let Some(p) = st.central_peers.get_mut(&peer_id) {
                        if let CentralPeerTransport::BluezDbus {
                            in_flight_write, ..
                        } = &mut p.transport
                        {
                            *in_flight_write = false;
                        }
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
            Ok(ActorCmd::Shutdown { reply }) => {
                shutdown_reply = Some(reply);
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                break;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }

        if let Some(reply) = shutdown_reply {
            actor_shutdown.store(true, Ordering::Release);
            let cancels = tracker.stop_scan();
            for c in cancels {
                c.store(true, Ordering::Release);
            }
            *active_scan_uuid.lock().unwrap() = None;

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
                        let _ = run_bounded(
                            config.cleanup_timeout,
                            None,
                            adv_mgr.call::<_, _, ()>("UnregisterAdvertisement", &(p,)),
                        )
                        .await;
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
                        let _ = run_bounded(
                            config.cleanup_timeout,
                            None,
                            gatt_mgr.call::<_, _, ()>("UnregisterApplication", &(p,)),
                        )
                        .await;
                    }
                }
            }
            if !is_peripheral {
                stop_le_discovery(&conn, &adapter_path, Duration::from_millis(1200), true).await;
            }
            let open_peers: Vec<CentralPeer> = {
                let mut st = shared.lock().unwrap();
                st.notify_pipes.clear();
                st.central_path_to_peer.clear();
                st.central_peers.drain().map(|(_, p)| p).collect()
            };
            let driver = ZbusCentralDriver::new(conn.clone(), adapter_path.clone(), None);
            for peer in open_peers {
                match peer.transport {
                    CentralPeerTransport::DirectLeAtt { link } => {
                        link.close(false);
                    }
                    CentralPeerTransport::BluezDbus { .. } => {
                        let ephemeral = run_bounded(
                            Duration::from_millis(400),
                            None,
                            driver.get_device_snapshot(&peer.device_path),
                        )
                        .await
                        .ok()
                        .and_then(|r| r.ok())
                        .map(|s| s.is_ephemeral_unpaired())
                        .unwrap_or(false);
                        let _ = abort_connect_cleanup(
                            &driver,
                            &peer.device_path,
                            ephemeral,
                            &config,
                        )
                        .await;
                    }
                }
            }
            let _ = reply.send(());
            break;
        }

        // Dispatch Central discovery matching immediately on live D-Bus hints or every 250ms poll.
        if tracker.is_scanning() {
            let should_check = !pending_hint_devices.is_empty()
                || last_scan_poll.elapsed() >= Duration::from_millis(250);
            if should_check {
                last_scan_poll = Instant::now();
                let hinted: Vec<String> = pending_hint_devices.drain().collect();
                dispatch_central_discovery_candidates(
                    &conn,
                    &adapter_path,
                    &hinted,
                    &outbound_uuid,
                    &inbound_uuid,
                    &shared,
                    &mut tracker,
                    &config,
                    &actor_cmd_tx,
                    &events,
                )
                .await;
            }
        }
    }
}

async fn evict_stale_ephemeral_devices(
    conn: &Connection,
    adapter_path: &str,
    shared: &Arc<Mutex<SharedState>>,
    config: &CentralConnectConfig,
) -> usize {
    let Ok(root) = Proxy::new(conn, BLUEZ_DEST, "/", "org.freedesktop.DBus.ObjectManager").await
    else {
        return 0;
    };
    let Ok(Ok(objects)) = run_bounded(
        config.discovery_op_timeout,
        None,
        root.call::<_, _, ManagedObjects>("GetManagedObjects", &()),
    )
    .await
    else {
        return 0;
    };
    let devices = extract_devices_for_adapter(&objects, adapter_path);
    let active_paths: HashSet<String> = shared
        .lock()
        .unwrap()
        .central_path_to_peer
        .keys()
        .cloned()
        .collect();
    let to_evict = CentralScanTracker::select_evictable_stale_devices(
        &devices,
        &active_paths,
        config.max_evict_per_scan,
    );
    if to_evict.is_empty() {
        return 0;
    }
    let Ok(adapter) = Proxy::new(conn, BLUEZ_DEST, adapter_path, "org.bluez.Adapter1").await else {
        return 0;
    };
    let deadline = Instant::now() + config.evict_budget;
    let mut removed = 0usize;
    for path in to_evict {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let step_t = Duration::from_millis(500).min(deadline.saturating_duration_since(now));
        if let Ok(obj_path) = ObjectPath::try_from(path.as_str()) {
            if matches!(
                run_bounded(step_t, None, adapter.call::<_, _, ()>("RemoveDevice", &(obj_path,)))
                    .await,
                Ok(Ok(()))
            ) {
                removed += 1;
            }
        }
    }
    removed
}

#[allow(clippy::too_many_arguments)]
async fn dispatch_central_discovery_candidates(
    conn: &Connection,
    adapter_path: &str,
    hinted_paths: &[String],
    outbound_uuid: &str,
    inbound_uuid: &str,
    shared: &Arc<Mutex<SharedState>>,
    tracker: &mut CentralScanTracker,
    config: &CentralConnectConfig,
    actor_cmd_tx: &Sender<ActorCmd>,
    events: &Sender<BlePlatformEvent>,
) {
    let Some(target_uuid_lower) = tracker.target_uuid().map(str::to_owned) else {
        return;
    };
    // Serialize one LE connect attempt at a time per adapter so Intel/combo controllers do not
    // collide on concurrent HCI LE Create Connection calls while discovery is paused.
    if tracker.has_in_flight_connects() {
        return;
    }

    let mut snapshots: Vec<BluezDeviceSnapshot> = Vec::new();
    let driver = ZbusCentralDriver::new(conn.clone(), adapter_path.to_owned(), None);

    if !hinted_paths.is_empty() {
        for p in hinted_paths {
            if let Ok(Ok(snap)) =
                run_bounded(Duration::from_millis(500), None, driver.get_device_snapshot(p)).await
            {
                snapshots.push(snap);
            }
        }
    }

    let active_paths: HashSet<String> = shared
        .lock()
        .unwrap()
        .central_path_to_peer
        .keys()
        .cloned()
        .collect();
    let mut candidates =
        tracker.select_connect_candidates(&snapshots, &active_paths, Instant::now());

    if candidates.is_empty() {
        if let Ok(root) =
            Proxy::new(conn, BLUEZ_DEST, "/", "org.freedesktop.DBus.ObjectManager").await
        {
            if let Ok(Ok(objects)) = run_bounded(
                config.discovery_op_timeout,
                None,
                root.call::<_, _, ManagedObjects>("GetManagedObjects", &()),
            )
            .await
            {
                let all_devices = extract_devices_for_adapter(&objects, adapter_path);
                candidates =
                    tracker.select_connect_candidates(&all_devices, &active_paths, Instant::now());
            }
        }
    }

    let Some(candidate) = candidates.into_iter().next() else {
        return;
    };

    let Some((generation, cancel)) = tracker.begin_connect(candidate.path.clone()) else {
        return;
    };

    // Pause active LE discovery before connecting so combo controllers (e.g. Intel AX210)
    // do not suffer scan-vs-LE-create-connection HCI contention; resumed when worker completes.
    if tracker.is_discovery_active() {
        stop_le_discovery(conn, adapter_path, Duration::from_millis(1500), false).await;
        tracker.mark_discovery_paused_for_connect(true);
    }

    let _ = events.send(BlePlatformEvent::Log(format!(
        "Linux BlueZ matched device {} (addr_type={}, rssi={:?}, ephemeral={}, gen={}), starting bounded LE connect & GATT resolve",
        candidate.path,
        candidate.address_type,
        candidate.rssi,
        candidate.is_ephemeral_unpaired(),
        generation
    )));

    let conn_w = conn.clone();
    let adapter_w = adapter_path.to_owned();
    let dev_path_w = candidate.path.clone();
    let rssi_w = candidate.rssi;
    let target_w = target_uuid_lower;
    let out_w = outbound_uuid.to_ascii_lowercase();
    let in_w = inbound_uuid.to_ascii_lowercase();
    let cfg_w = *config;
    let tx_w = actor_cmd_tx.clone();
    let events_w = events.clone();

    if std::thread::Builder::new()
        .name(format!("mds-ble-conn-{generation}"))
        .spawn(move || {
            async_io::block_on(async move {
                let drv = ZbusCentralDriver::new(conn_w, adapter_w, Some(events_w.clone()));
                let events_log = events_w.clone();
                let outcome = connect_and_resolve_central_peer(
                    &drv,
                    &dev_path_w,
                    &target_w,
                    &out_w,
                    &in_w,
                    &cfg_w,
                    &cancel,
                    move |msg| {
                        let _ = events_log.send(BlePlatformEvent::Log(msg));
                    },
                )
                .await;
                let direct_session = drv.take_direct_session();
                let _ = tx_w.send(ActorCmd::ConnectCompleted {
                    generation,
                    device_path: dev_path_w,
                    rssi: rssi_w,
                    outcome,
                    direct_session,
                });
            });
        })
        .is_err()
    {
        tracker.finish_connect_failure(
            &candidate.path,
            generation,
            Instant::now(),
            config.retry_base_backoff,
            config.retry_max_backoff,
        );
        if tracker.should_resume_discovery()
            && start_le_discovery(conn, adapter_path, config.discovery_op_timeout, events)
                .await
                .is_ok()
        {
            tracker.mark_discovery_paused_for_connect(false);
            tracker.set_discovery_active(true);
        }
    }
}
