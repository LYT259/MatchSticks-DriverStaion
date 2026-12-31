//! Integration tests exercising the REAL Swift `DSCoreBluetoothProtoFFI` C ABI
//! (`SwiftHostEngine`, `SwiftClientEngine`, BT-SAR fragmentation/reassembly, UUIDv5, RoomMeta)
//! across Direction A & Direction B, bounded MTU (185B & 20B fallback), mid-session MTU shrink,
//! multi-peer backpressure / slow-peer isolation, deterministic SAR fault injection,
//! disconnect/reconnect cleanup, and cross-version MSRM v2 -> v1 fail-closed rejection.
//!
//! Runs on macOS, Linux, and Windows CI whenever the default `swift-ffi` feature is enabled.

#![cfg(feature = "swift-ffi")]

use mds_ble::ffi::{
    characteristic_uuid, decode_room_meta, encode_room_meta, service_uuid, SwiftClientEngine,
    SwiftHostEngine,
};
use mds_ble::msrm_v2::{
    BtSarFragmenter, BT_SAR_BOUNDED_BLE_MTU, BT_SAR_MIN_PAYLOAD_MTU,
};
use mds_ble::relay::{make_emergency_frame, FaultRule};
use mds_ble::{
    BleAdapterState, BlePlatformBackend, BlePlatformEvent, BleTopology, BleWriteResult,
    CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID, CHAR_ROOM_META_UUID,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};

/// Multi-client in-memory BLE loopback bus wired directly to real Swift FFI engines.
struct FfiLoopbackBus {
    topology: BleTopology,
    host_tx: Sender<BlePlatformEvent>,
    client_txs: Mutex<HashMap<u64, Sender<BlePlatformEvent>>>,
    peer_mtus: Mutex<HashMap<u64, i32>>,
    default_mtu: Mutex<i32>,
    host_adv: Mutex<Option<(String, Vec<u8>)>>,
    client_advs: Mutex<HashMap<u64, (String, Vec<u8>)>>,
    host_backpressured_peers: Mutex<HashSet<u64>>,
    fault_rules: Mutex<Vec<FaultRule>>,
    tx_counters: Mutex<HashMap<u64, u64>>,
    held_reorder: Mutex<HashMap<u64, Vec<u8>>>,
    max_fragment_seen: Mutex<usize>,
}

impl FfiLoopbackBus {
    fn new(topology: BleTopology, initial_mtu: i32) -> (Arc<Self>, Receiver<BlePlatformEvent>) {
        let (host_tx, host_rx) = mpsc::channel();
        let bus = Arc::new(Self {
            topology,
            host_tx,
            client_txs: Mutex::new(HashMap::new()),
            peer_mtus: Mutex::new(HashMap::new()),
            default_mtu: Mutex::new(initial_mtu),
            host_adv: Mutex::new(None),
            client_advs: Mutex::new(HashMap::new()),
            host_backpressured_peers: Mutex::new(HashSet::new()),
            fault_rules: Mutex::new(Vec::new()),
            tx_counters: Mutex::new(HashMap::new()),
            held_reorder: Mutex::new(HashMap::new()),
            max_fragment_seen: Mutex::new(0),
        });
        (bus, host_rx)
    }

    fn register_client(&self, peer_id: u64) -> Receiver<BlePlatformEvent> {
        let (tx, rx) = mpsc::channel();
        self.client_txs.lock().unwrap().insert(peer_id, tx);
        rx
    }

    fn set_peer_mtu(&self, peer_id: u64, mtu: i32) {
        self.peer_mtus.lock().unwrap().insert(peer_id, mtu);
    }

    fn set_all_mtu(&self, mtu: i32) {
        *self.default_mtu.lock().unwrap() = mtu;
        for val in self.peer_mtus.lock().unwrap().values_mut() {
            *val = mtu;
        }
    }

    fn set_host_backpressured(&self, peer_id: u64, paused: bool) {
        let mut set = self.host_backpressured_peers.lock().unwrap();
        if paused {
            set.insert(peer_id);
        } else {
            set.remove(&peer_id);
        }
    }

    fn add_fault_rule(&self, rule: FaultRule) {
        self.fault_rules.lock().unwrap().push(rule);
    }

    fn reset_max_fragment_seen(&self) {
        *self.max_fragment_seen.lock().unwrap() = 0;
    }

    fn max_fragment_seen(&self) -> usize {
        *self.max_fragment_seen.lock().unwrap()
    }

    fn mtu_for(&self, peer_id: u64) -> i32 {
        self.peer_mtus
            .lock()
            .unwrap()
            .get(&peer_id)
            .copied()
            .unwrap_or_else(|| *self.default_mtu.lock().unwrap())
    }

    fn route_fragment(&self, from_host: bool, peer_id: u64, fragment: &[u8]) {
        {
            let mut max_seen = self.max_fragment_seen.lock().unwrap();
            if fragment.len() > *max_seen {
                *max_seen = fragment.len();
            }
        }
        let key = if from_host { peer_id } else { peer_id | (1u64 << 63) };
        let nth = {
            let mut counts = self.tx_counters.lock().unwrap();
            let c = counts.entry(key).or_insert(0);
            *c += 1;
            *c
        };

        let mut drop_it = false;
        let mut dup_it = false;
        let mut hold_it = false;
        if from_host {
            let rules = self.fault_rules.lock().unwrap().clone();
            for rule in rules {
                match rule {
                    FaultRule::DropNthFragment {
                        peer_id: p,
                        nth: n,
                    } if p == peer_id && n == nth => drop_it = true,
                    FaultRule::ReorderPairAt {
                        peer_id: p,
                        first_nth,
                    } if p == peer_id && first_nth == nth => hold_it = true,
                    FaultRule::DuplicateNthFragment {
                        peer_id: p,
                        nth: n,
                    } if p == peer_id && n == nth => dup_it = true,
                    _ => {}
                }
            }
        }

        if drop_it {
            return;
        }
        if hold_it {
            self.held_reorder
                .lock()
                .unwrap()
                .insert(peer_id, fragment.to_vec());
            return;
        }

        let send_one = |bytes: Vec<u8>| {
            if from_host {
                if let Some(tx) = self.client_txs.lock().unwrap().get(&peer_id) {
                    let _ = tx.send(BlePlatformEvent::FragmentReceived { peer_id, bytes });
                }
            } else {
                let _ = self
                    .host_tx
                    .send(BlePlatformEvent::FragmentReceived { peer_id, bytes });
            }
        };

        send_one(fragment.to_vec());
        if dup_it {
            send_one(fragment.to_vec());
        }
        if from_host {
            if let Some(held) = self.held_reorder.lock().unwrap().remove(&peer_id) {
                send_one(held);
            }
        }
    }
}

struct FfiHostBackend {
    bus: Arc<FfiLoopbackBus>,
}

impl BlePlatformBackend for FfiHostBackend {
    fn adapter_state(&self) -> BleAdapterState {
        BleAdapterState::PoweredOn
    }
    fn can_actively_disconnect_peer(&self) -> bool {
        true
    }
    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        *self.bus.host_adv.lock().unwrap() = Some((service_uuid.to_owned(), meta_bytes.to_vec()));
        true
    }
    fn stop_advertising(&self) {
        *self.bus.host_adv.lock().unwrap() = None;
    }
    fn start_scanning(&self, service_uuid: &str) -> bool {
        let advs: Vec<(u64, Vec<u8>)> = self
            .bus
            .client_advs
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, (u, _))| u == service_uuid)
            .map(|(pid, (_, m))| (*pid, m.clone()))
            .collect();
        for (pid, meta) in advs {
            let _ = self.bus.host_tx.send(BlePlatformEvent::PeerDiscovered {
                peer_id: pid,
                meta_bytes: meta,
                rssi: Some(-42),
            });
        }
        true
    }
    fn stop_scanning(&self) {}
    fn open_link(&self, peer_id: u64) -> bool {
        let mtu = self.bus.mtu_for(peer_id);
        let _ = self.bus.host_tx.send(BlePlatformEvent::PeerConnected {
            peer_id,
            mtu_payload: mtu,
        });
        if let Some(tx) = self.bus.client_txs.lock().unwrap().get(&peer_id) {
            let _ = tx.send(BlePlatformEvent::PeerConnected {
                peer_id,
                mtu_payload: mtu,
            });
        }
        true
    }
    fn close_link(&self, peer_id: u64) {
        if let Some(tx) = self.bus.client_txs.lock().unwrap().get(&peer_id) {
            let _ = tx.send(BlePlatformEvent::PeerDisconnected {
                peer_id,
                reason: "host close".to_owned(),
            });
        }
    }
    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        if self
            .bus
            .host_backpressured_peers
            .lock()
            .unwrap()
            .contains(&peer_id)
        {
            return BleWriteResult::Backpressured;
        }
        self.bus.route_fragment(true, peer_id, fragment);
        BleWriteResult::Accepted
    }
    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        self.bus.mtu_for(peer_id)
    }
    fn shutdown(&self) {}
}

struct FfiClientBackend {
    peer_id: u64,
    bus: Arc<FfiLoopbackBus>,
}

impl BlePlatformBackend for FfiClientBackend {
    fn adapter_state(&self) -> BleAdapterState {
        BleAdapterState::PoweredOn
    }
    fn can_actively_disconnect_peer(&self) -> bool {
        true
    }
    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        self.bus
            .client_advs
            .lock()
            .unwrap()
            .insert(self.peer_id, (service_uuid.to_owned(), meta_bytes.to_vec()));
        if self.bus.topology == BleTopology::HostCentral {
            let _ = self.bus.host_tx.send(BlePlatformEvent::PeerDiscovered {
                peer_id: self.peer_id,
                meta_bytes: meta_bytes.to_vec(),
                rssi: Some(-44),
            });
        }
        true
    }
    fn stop_advertising(&self) {
        self.bus.client_advs.lock().unwrap().remove(&self.peer_id);
    }
    fn start_scanning(&self, service_uuid: &str) -> bool {
        if self.bus.topology == BleTopology::HostPeripheral {
            if let Some((adv_uuid, meta)) = self.bus.host_adv.lock().unwrap().clone() {
                if adv_uuid == service_uuid {
                    if let Some(tx) = self.bus.client_txs.lock().unwrap().get(&self.peer_id) {
                        let _ = tx.send(BlePlatformEvent::PeerDiscovered {
                            peer_id: self.peer_id,
                            meta_bytes: meta,
                            rssi: Some(-40),
                        });
                    }
                }
            }
        }
        true
    }
    fn stop_scanning(&self) {}
    fn open_link(&self, peer_id: u64) -> bool {
        let mtu = self.bus.mtu_for(self.peer_id);
        let _ = self.bus.host_tx.send(BlePlatformEvent::PeerConnected {
            peer_id: self.peer_id,
            mtu_payload: mtu,
        });
        if let Some(tx) = self.bus.client_txs.lock().unwrap().get(&self.peer_id) {
            let _ = tx.send(BlePlatformEvent::PeerConnected {
                peer_id,
                mtu_payload: mtu,
            });
        }
        true
    }
    fn close_link(&self, _peer_id: u64) {
        let _ = self.bus.host_tx.send(BlePlatformEvent::PeerDisconnected {
            peer_id: self.peer_id,
            reason: "client close".to_owned(),
        });
    }
    fn write_fragment(&self, _peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        self.bus.route_fragment(false, self.peer_id, fragment);
        BleWriteResult::Accepted
    }
    fn negotiated_mtu_payload(&self, _peer_id: u64) -> i32 {
        self.bus.mtu_for(self.peer_id)
    }
    fn shutdown(&self) {}
}

fn drain_all(
    host: &SwiftHostEngine,
    host_rx: &Receiver<BlePlatformEvent>,
    clients: &[(u64, &SwiftClientEngine, &Receiver<BlePlatformEvent>, &str)],
    code: &str,
) {
    for _ in 0..64 {
        let mut progressed = false;
        while let Ok(ev) = host_rx.try_recv() {
            progressed = true;
            match ev {
                BlePlatformEvent::PeerDiscovered {
                    peer_id,
                    meta_bytes,
                    ..
                } => host.on_discover(peer_id, &meta_bytes),
                BlePlatformEvent::PeerConnected { peer_id, .. } => host.on_connect(peer_id),
                BlePlatformEvent::PeerDisconnected { peer_id, .. } => host.on_disconnect(peer_id),
                BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
                    host.on_fragment(peer_id, &bytes)
                }
                BlePlatformEvent::ReadyToWrite { peer_id } => host.on_ready_to_write(peer_id),
                BlePlatformEvent::AdapterStateChanged(st) => host.on_adapter_state(st),
                BlePlatformEvent::ScanningStopped { reason } => host.on_scan_stopped(reason),
                BlePlatformEvent::AdvertisingFailed { reason } => host.on_advertising_failed(reason),
                BlePlatformEvent::Log(_) => {}
            }
        }
        for &(pid, client, rx, name) in clients {
            while let Ok(ev) = rx.try_recv() {
                progressed = true;
                match ev {
                    BlePlatformEvent::PeerDiscovered {
                        peer_id,
                        meta_bytes,
                        ..
                    } => {
                        client.on_discover(peer_id, &meta_bytes);
                        let _ = client.join(code, name, peer_id);
                    }
                    BlePlatformEvent::PeerConnected { peer_id, .. } => client.on_connect(peer_id),
                    BlePlatformEvent::PeerDisconnected { peer_id, .. } => {
                        client.on_disconnect(peer_id, false)
                    }
                    BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
                        client.on_fragment(peer_id, &bytes)
                    }
                    BlePlatformEvent::ReadyToWrite { .. } => client.on_ready_to_write(),
                    BlePlatformEvent::AdapterStateChanged(st) => client.on_adapter_state(st),
                    BlePlatformEvent::ScanningStopped { reason } => client.on_scan_stopped(reason),
                    BlePlatformEvent::AdvertisingFailed { reason } => {
                        client.on_advertising_failed(reason)
                    }
                    BlePlatformEvent::Log(_) => {}
                }
            }
            let _ = pid;
        }
        if !progressed {
            break;
        }
    }
}

#[test]
fn ffi_direction_a_and_b_round_trip_with_mid_session_mtu_shrink_185b_to_20b() {
    assert_eq!(characteristic_uuid(0).as_deref(), Some(CHAR_ROOM_META_UUID));
    assert_eq!(
        characteristic_uuid(1).as_deref(),
        Some(CHAR_CLIENT_TO_HOST_UUID)
    );
    assert_eq!(
        characteristic_uuid(2).as_deref(),
        Some(CHAR_HOST_TO_CLIENT_UUID)
    );

    for topo in [BleTopology::HostPeripheral, BleTopology::HostCentral] {
        let (bus, host_rx) = FfiLoopbackBus::new(topo, BT_SAR_BOUNDED_BLE_MTU as i32);
        let client_rx = bus.register_client(101);

        let client_outputs = Arc::new(Mutex::new(Vec::<String>::new()));
        let co = Arc::clone(&client_outputs);

        let host = SwiftHostEngine::new(
            Arc::new(FfiHostBackend {
                bus: Arc::clone(&bus),
            }),
            topo,
            0xF001,
            |_| {},
            |_| {},
        )
        .expect("host engine");
        let client = SwiftClientEngine::new(
            Arc::new(FfiClientBackend {
                peer_id: 101,
                bus: Arc::clone(&bus),
            }),
            topo,
            0xF002,
            move |j| {
                if let Ok(mut g) = co.lock() {
                    g.push(j);
                }
            },
            |_| {},
        )
        .expect("client engine");

        let code = host.create_room("FFI Host").unwrap();
        assert!(service_uuid(&code, topo).is_some());
        let meta = encode_room_meta(topo, "FFI Host").unwrap();
        assert_eq!(decode_room_meta(&meta), Some((topo, "FFI Host".to_owned())));

        match topo {
            BleTopology::HostPeripheral => client.start_discovery(&code, None).unwrap(),
            BleTopology::HostCentral => client.join(&code, "FFI Member", 0).unwrap(),
        }

        let roster = [(101u64, &client, &client_rx, "FFI Member")];
        drain_all(&host, &host_rx, &roster, &code);
        let st: Value = serde_json::from_str(&client.status_json()).unwrap();
        assert_eq!(st["stage"], "inRoom", "topo={}", topo.label());
        assert!(bus.max_fragment_seen() <= BT_SAR_BOUNDED_BLE_MTU);

        // Shrink MTU mid-session to 20B minimum BLE fallback, then toggle Ready, startMatch, abortMatch!
        bus.set_all_mtu(BT_SAR_MIN_PAYLOAD_MTU as i32);
        bus.reset_max_fragment_seen();

        host.set_ready(true);
        client.set_ready(true);
        drain_all(&host, &host_rx, &roster, &code);
        let st2: Value = serde_json::from_str(&client.status_json()).unwrap();
        assert_eq!(st2["isReady"], true, "topo={}: Ready over 20B MTU", topo.label());

        host.start_match();
        drain_all(&host, &host_rx, &roster, &code);
        assert!(
            client_outputs
                .lock()
                .unwrap()
                .iter()
                .any(|s| s.contains("\"event\":\"matchArmed\"")),
            "topo={}: matchArmed over 20B MTU",
            topo.label()
        );
        assert!(
            bus.max_fragment_seen() <= BT_SAR_MIN_PAYLOAD_MTU,
            "topo={}: expected chunks <= 20B after MTU shrink, saw {}",
            topo.label(),
            bus.max_fragment_seen()
        );

        host.abort_match();
        drain_all(&host, &host_rx, &roster, &code);
        let outputs_after_abort = client_outputs.lock().unwrap().clone();
        assert!(
            outputs_after_abort
                .iter()
                .any(|s| s.contains("\"event\":\"matchEnded\"") && s.contains("abortedByHost")),
            "topo={}: abortMatch must deliver matchEnded(abortedByHost) over 20B MTU, got {outputs_after_abort:?}",
            topo.label()
        );

        host.close_room();
        drain_all(&host, &host_rx, &roster, &code);
        let outputs_after_close = client_outputs.lock().unwrap().clone();
        assert!(
            outputs_after_close
                .iter()
                .any(|s| s.contains("\"kind\":\"disableAndAbort\"")),
            "topo={}: closeRoom must emit disableAndAbort over 20B MTU, got {outputs_after_close:?}",
            topo.label()
        );
    }
}

#[test]
fn ffi_slow_peer_backpressure_isolates_stalled_client_from_healthy_client() {
    let (bus, host_rx) = FfiLoopbackBus::new(BleTopology::HostPeripheral, BT_SAR_MIN_PAYLOAD_MTU as i32);
    let rx1 = bus.register_client(101);
    let rx2 = bus.register_client(102);

    let out1 = Arc::new(Mutex::new(Vec::<String>::new()));
    let out2 = Arc::new(Mutex::new(Vec::<String>::new()));
    let o1 = Arc::clone(&out1);
    let o2 = Arc::clone(&out2);

    let host = SwiftHostEngine::new(
        Arc::new(FfiHostBackend {
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF101,
        |_| {},
        |_| {},
    )
    .unwrap();
    let client1 = SwiftClientEngine::new(
        Arc::new(FfiClientBackend {
            peer_id: 101,
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF102,
        move |j| {
            if let Ok(mut g) = o1.lock() {
                g.push(j);
            }
        },
        |_| {},
    )
    .unwrap();
    let client2 = SwiftClientEngine::new(
        Arc::new(FfiClientBackend {
            peer_id: 102,
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF103,
        move |j| {
            if let Ok(mut g) = o2.lock() {
                g.push(j);
            }
        },
        |_| {},
    )
    .unwrap();

    let code = host.create_room("Multi Host").unwrap();
    client1.start_discovery(&code, None).unwrap();
    client2.start_discovery(&code, None).unwrap();
    let roster = [
        (101u64, &client1, &rx1, "Healthy Peer"),
        (102u64, &client2, &rx2, "Slow Peer"),
    ];
    drain_all(&host, &host_rx, &roster, &code);

    assert_eq!(
        serde_json::from_str::<Value>(&client1.status_json()).unwrap()["stage"],
        "inRoom"
    );
    assert_eq!(
        serde_json::from_str::<Value>(&client2.status_json()).unwrap()["stage"],
        "inRoom"
    );

    // Both clients become Ready first, then pause host->client2 writes with backpressure
    // while client1 stays healthy.
    host.set_ready(true);
    client1.set_ready(true);
    client2.set_ready(true);
    drain_all(&host, &host_rx, &roster, &code);
    bus.set_host_backpressured(102, true);
    host.start_match();
    drain_all(&host, &host_rx, &roster, &code);

    // Healthy client1 MUST receive matchArmed immediately even though client2 is stalled!
    assert!(out1
        .lock()
        .unwrap()
        .clone()
        .iter()
        .any(|s| s.contains("\"event\":\"matchArmed\"")));
    assert!(!out2
        .lock()
        .unwrap()
        .clone()
        .iter()
        .any(|s| s.contains("\"event\":\"matchArmed\"")));

    // Release backpressure on client2 and signal ReadyToWrite -> client2 drains queued matchArmed!
    bus.set_host_backpressured(102, false);
    host.on_ready_to_write(102);
    drain_all(&host, &host_rx, &roster, &code);
    assert!(out2
        .lock()
        .unwrap()
        .clone()
        .iter()
        .any(|s| s.contains("\"event\":\"matchArmed\"")));

    host.close_room();
}

#[test]
fn ffi_sar_fault_injection_drop_reorder_duplicate_fails_closed_on_real_swift_engine() {
    for (label, rule) in [
        ("drop", FaultRule::DropNthFragment { peer_id: 101, nth: 2 }),
        (
            "reorder",
            FaultRule::ReorderPairAt {
                peer_id: 101,
                first_nth: 2,
            },
        ),
        (
            "duplicate",
            FaultRule::DuplicateNthFragment { peer_id: 101, nth: 2 },
        ),
    ] {
        let (bus, host_rx) =
            FfiLoopbackBus::new(BleTopology::HostPeripheral, BT_SAR_MIN_PAYLOAD_MTU as i32);
        let rx1 = bus.register_client(101);
        let client_outputs = Arc::new(Mutex::new(Vec::<String>::new()));
        let client_events = Arc::new(Mutex::new(Vec::<String>::new()));
        let co = Arc::clone(&client_outputs);
        let ce = Arc::clone(&client_events);

        let host = SwiftHostEngine::new(
            Arc::new(FfiHostBackend {
                bus: Arc::clone(&bus),
            }),
            BleTopology::HostPeripheral,
            0xF201,
            |_| {},
            |_| {},
        )
        .unwrap();
        let client = SwiftClientEngine::new(
            Arc::new(FfiClientBackend {
                peer_id: 101,
                bus: Arc::clone(&bus),
            }),
            BleTopology::HostPeripheral,
            0xF202,
            move |j| {
                if let Ok(mut g) = co.lock() {
                    g.push(j);
                }
            },
            move |j| {
                if let Ok(mut g) = ce.lock() {
                    g.push(j);
                }
            },
        )
        .unwrap();

        let code = host.create_room("Fault Host").unwrap();
        // Inject fault on the very first Host->Client multi-chunk joined snapshot at 20B MTU.
        bus.add_fault_rule(rule);
        client.start_discovery(&code, None).unwrap();
        let roster = [(101u64, &client, &rx1, "Fault Member")];
        drain_all(&host, &host_rx, &roster, &code);

        let evs = client_events.lock().unwrap().clone();
        assert!(
            evs.iter().any(|e| e.contains("linkDown") && e.contains("sarError")),
            "fault={label}: expected fail-closed linkDown(sarError), got events={evs:?}"
        );
        let st: Value = serde_json::from_str(&client.status_json()).unwrap();
        assert_ne!(st["stage"], "inRoom", "fault={label}: corrupted stream must not enter room");
        host.close_room();
    }
}

#[test]
fn ffi_v1_engine_rejects_msrm_v2_framed_payload_fail_closed_without_downgrade() {
    let (bus, host_rx) =
        FfiLoopbackBus::new(BleTopology::HostPeripheral, BT_SAR_BOUNDED_BLE_MTU as i32);
    let _rx1 = bus.register_client(101);
    let host_events = Arc::new(Mutex::new(Vec::<String>::new()));
    let he = Arc::clone(&host_events);

    let host = SwiftHostEngine::new(
        Arc::new(FfiHostBackend {
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF301,
        |_| {},
        move |j| {
            if let Ok(mut g) = he.lock() {
                g.push(j);
            }
        },
    )
    .unwrap();
    let _code = host.create_room("V1 Guard Host").unwrap();
    host.on_connect(101);

    // Encode a real MSRM v2 Emergency frame and wrap it in valid BT-SAR.
    let v2_wire = make_emergency_frame(0x1234, 2, 1).encode().unwrap();
    let mut frag = BtSarFragmenter::new(0);
    let chunks = frag.fragment(&v2_wire, BT_SAR_BOUNDED_BLE_MTU).unwrap();
    assert_eq!(chunks.len(), 1);
    host.on_fragment(101, &chunks[0]);

    let evs = host_events.lock().unwrap().clone();
    assert!(
        evs.iter()
            .any(|e| e.contains("peerDropped") && e.contains("unsupported protocol version 2")),
        "v1 SwiftHostEngine must reject MSRM v2 frame fail-closed: {evs:?}"
    );
    let _ = host_rx;
    host.close_room();
}

#[test]
fn ffi_disconnect_mid_reassembly_and_clean_reconnect_without_stale_leak() {
    let (bus, host_rx) =
        FfiLoopbackBus::new(BleTopology::HostPeripheral, BT_SAR_MIN_PAYLOAD_MTU as i32);
    bus.set_peer_mtu(101, BT_SAR_MIN_PAYLOAD_MTU as i32);
    let rx1 = bus.register_client(101);
    let client_outputs = Arc::new(Mutex::new(Vec::<String>::new()));
    let co = Arc::clone(&client_outputs);

    let host = SwiftHostEngine::new(
        Arc::new(FfiHostBackend {
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF401,
        |_| {},
        |_| {},
    )
    .unwrap();
    let client = SwiftClientEngine::new(
        Arc::new(FfiClientBackend {
            peer_id: 101,
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF402,
        move |j| co.lock().unwrap().push(j),
        |_| {},
    )
    .unwrap();

    let code = host.create_room("Reconnect Host").unwrap();
    client.start_discovery(&code, None).unwrap();
    let roster = [(101u64, &client, &rx1, "Reconnect Member")];
    drain_all(&host, &host_rx, &roster, &code);
    assert_eq!(
        serde_json::from_str::<Value>(&client.status_json()).unwrap()["stage"],
        "inRoom"
    );

    // Feed only the first fragment of a synthetic multi-chunk v1 frame to leave Host mid-reassembly,
    // then disconnect Peer 101 and reconnect cleanly on Peer 102 at 185B MTU.
    let partial_v1_header: [u8; 20] = [
        0x01, 0x01, 0x00, 0x04, // BT-SAR START, seq=1, frag=0/4
        b'M', b'S', b'R', b'M', 0x01, 0x00, 0x0D, 0x00, 0x00, 0x30, // MSRM v1 declared=48B
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
    ];
    host.on_fragment(101, &partial_v1_header);
    host.on_disconnect(101);
    client.on_disconnect(101, false);

    assert!(client_outputs
        .lock()
        .unwrap()
        .iter()
        .any(|s| s.contains("\"kind\":\"disableAndAbort\"")));

    // Reconnect fresh client peer 102 at 185B MTU -> must reach inRoom cleanly with 0 stale bytes!
    bus.set_peer_mtu(102, BT_SAR_BOUNDED_BLE_MTU as i32);
    let rx2 = bus.register_client(102);
    let out2 = Arc::new(Mutex::new(Vec::<String>::new()));
    let o2 = Arc::clone(&out2);
    let client2 = SwiftClientEngine::new(
        Arc::new(FfiClientBackend {
            peer_id: 102,
            bus: Arc::clone(&bus),
        }),
        BleTopology::HostPeripheral,
        0xF403,
        move |j| {
            if let Ok(mut g) = o2.lock() {
                g.push(j);
            }
        },
        |_| {},
    )
    .unwrap();
    client2.start_discovery(&code, None).unwrap();
    let roster2 = [(102u64, &client2, &rx2, "Fresh Member")];
    drain_all(&host, &host_rx, &roster2, &code);
    assert_eq!(
        serde_json::from_str::<Value>(&client2.status_json()).unwrap()["stage"],
        "inRoom"
    );
    host.set_ready(true);
    client2.set_ready(true);
    drain_all(&host, &host_rx, &roster2, &code);
    host.start_match();
    drain_all(&host, &host_rx, &roster2, &code);
    assert!(out2
        .lock()
        .unwrap()
        .iter()
        .any(|s| s.contains("\"event\":\"matchArmed\"")));
    host.close_room();
}
