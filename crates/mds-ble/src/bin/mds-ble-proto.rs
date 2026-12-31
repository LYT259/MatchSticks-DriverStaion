//! Headless Stage P1 BLE GATT prototype CLI (`mds-ble-proto`, ADR-0030).
//!
//! Subcommands:
//! - `probe`           : Inspect local BLE hardware, permissions, D-Bus policy, and zero-GPL status.
//! - `self-test`       : Offline in-memory FFI + Swift DSCore Host/Client round-trip verification (Direction A & B).
//! - `relay-self-test` : Offline MSRM v2 multi-frame priority relay + BT-SAR fault-injection + FFI loopback self-test.
//! - `host`            : Run a real BLE Host using Swift DSCore `MatchRoomBluetoothHostEngine` + platform BLE I/O.
//! - `join`            : Run a real BLE Member using Swift DSCore `MatchRoomBluetoothClientEngine` + platform BLE I/O.

use mds_ble::ffi::{
    decode_room_meta, encode_room_meta, service_uuid, SwiftClientEngine, SwiftHostEngine,
};
use mds_ble::msrm_v2::{BT_SAR_BOUNDED_BLE_MTU, BT_SAR_MIN_PAYLOAD_MTU};
use mds_ble::platform::{create_backend, probe_hardware};
use mds_ble::relay::run_msrm_v2_relay_self_test;
use mds_ble::{
    clamp_payload_limit, BleAdapterState, BlePlatformBackend, BlePlatformEvent, BleRole,
    BleTopology, BleWriteResult, LatencySummary,
};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn usage() -> &'static str {
    "mds-ble-proto (ADR-0030 Stage P1 BLE GATT prototype)\n\
     \n\
     USAGE:\n\
       mds-ble-proto probe\n\
       mds-ble-proto self-test\n\
       mds-ble-proto relay-self-test [--mtu <20..512>] [--seed <u64>] [--topology <a|b|both>]\n\
       mds-ble-proto host --topology <a|b> [--name <name>] [--seed <u64>] [--duration <secs>]\n\
                          [--auto-start] [--auto-start-delay <secs>] [--auto-abort-after <secs>]\n\
                          [--auto-close-after <secs>] [--auto-secs <n>] [--teleop-secs <n>] [--endgame-secs <n>]\n\
       mds-ble-proto join --topology <a|b> --code <6digits> [--name <name>] [--seed <u64>]\n\
                          [--duration <secs>] [--auto-ready] [--ready-cycles <n>]\n\
                          [--disconnect-after-ms <ms>]\n"
}

fn emit_jsonl(val: Value) {
    let mut stdout = std::io::stdout().lock();
    let _ = writeln!(stdout, "{val}");
    let _ = stdout.flush();
}

fn parse_flag_value(args: &[String], flag: &str) -> Option<String> {
    args.windows(2)
        .find(|w| w[0] == flag)
        .map(|w| w[1].clone())
}

fn has_flag(args: &[String], flag: &str) -> bool {
    args.iter().any(|a| a == flag)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some(cmd) = args.first().map(|s| s.as_str()) else {
        eprint!("{}", usage());
        std::process::exit(2);
    };

    let rc = match cmd {
        "probe" => run_probe(),
        "self-test" => run_self_test(),
        "relay-self-test" => run_relay_self_test(&args[1..]),
        "host" => run_host(&args[1..]),
        "join" => run_join(&args[1..]),
        "-h" | "--help" | "help" => {
            print!("{}", usage());
            0
        }
        other => {
            eprintln!("unknown subcommand: {other}\n\n{}", usage());
            2
        }
    };
    std::process::exit(rc);
}

fn run_probe() -> i32 {
    let report = probe_hardware();
    println!(
        "{}",
        serde_json::to_string_pretty(&report).unwrap_or_else(|_| "{}".to_owned())
    );
    0
}

// ============================================================================
// Offline in-memory FFI + Swift DSCore self-test (no BT hardware required)
// ============================================================================

struct MockBus {
    host_events: Sender<BlePlatformEvent>,
    client_events: Sender<BlePlatformEvent>,
    mtu: i32,
    host_adv: Mutex<Option<(String, Vec<u8>)>>,
    client_adv: Mutex<Option<(String, Vec<u8>)>>,
}

struct MockEndpoint {
    role: BleRole,
    topology: BleTopology,
    bus: Arc<MockBus>,
    connected: AtomicBool,
}

impl BlePlatformBackend for MockEndpoint {
    fn adapter_state(&self) -> BleAdapterState {
        BleAdapterState::PoweredOn
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        true
    }

    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        match self.role {
            BleRole::Host => {
                *self.bus.host_adv.lock().unwrap() =
                    Some((service_uuid.to_owned(), meta_bytes.to_vec()));
            }
            BleRole::Client => {
                *self.bus.client_adv.lock().unwrap() =
                    Some((service_uuid.to_owned(), meta_bytes.to_vec()));
                if self.topology == BleTopology::HostCentral {
                    let _ = self.bus.host_events.send(BlePlatformEvent::PeerDiscovered {
                        peer_id: 201,
                        meta_bytes: meta_bytes.to_vec(),
                        rssi: Some(-42),
                    });
                }
            }
        }
        true
    }

    fn stop_advertising(&self) {}

    fn start_scanning(&self, service_uuid: &str) -> bool {
        match self.role {
            BleRole::Client if self.topology == BleTopology::HostPeripheral => {
                if let Some((adv_uuid, meta)) = self.bus.host_adv.lock().unwrap().clone() {
                    if adv_uuid == service_uuid {
                        let _ = self.bus.client_events.send(BlePlatformEvent::PeerDiscovered {
                            peer_id: 101,
                            meta_bytes: meta,
                            rssi: Some(-40),
                        });
                    }
                }
            }
            BleRole::Host if self.topology == BleTopology::HostCentral => {
                if let Some((adv_uuid, meta)) = self.bus.client_adv.lock().unwrap().clone() {
                    if adv_uuid == service_uuid {
                        let _ = self.bus.host_events.send(BlePlatformEvent::PeerDiscovered {
                            peer_id: 201,
                            meta_bytes: meta,
                            rssi: Some(-41),
                        });
                    }
                }
            }
            _ => {}
        }
        true
    }

    fn stop_scanning(&self) {}

    fn open_link(&self, peer_id: u64) -> bool {
        self.connected.store(true, Ordering::SeqCst);
        let mtu = self.bus.mtu;
        let _ = self.bus.host_events.send(BlePlatformEvent::PeerConnected {
            peer_id,
            mtu_payload: mtu,
        });
        let _ = self.bus.client_events.send(BlePlatformEvent::PeerConnected {
            peer_id,
            mtu_payload: mtu,
        });
        true
    }

    fn close_link(&self, peer_id: u64) {
        if self.connected.swap(false, Ordering::SeqCst) {
            let _ = self.bus.host_events.send(BlePlatformEvent::PeerDisconnected {
                peer_id,
                reason: "mock close".to_owned(),
            });
            let _ = self
                .bus
                .client_events
                .send(BlePlatformEvent::PeerDisconnected {
                    peer_id,
                    reason: "mock close".to_owned(),
                });
        }
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        let target = match self.role {
            BleRole::Host => &self.bus.client_events,
            BleRole::Client => &self.bus.host_events,
        };
        let _ = target.send(BlePlatformEvent::FragmentReceived {
            peer_id,
            bytes: fragment.to_vec(),
        });
        BleWriteResult::Accepted
    }

    fn negotiated_mtu_payload(&self, _peer_id: u64) -> i32 {
        self.bus.mtu
    }

    fn shutdown(&self) {}
}

fn run_mock_topology(topology: BleTopology) -> Result<(), String> {
    run_mock_topology_with_mtu(topology, 244, true)
}

fn run_mock_topology_with_mtu(
    topology: BleTopology,
    mtu: i32,
    emit_event: bool,
) -> Result<(), String> {
    let (h_tx, h_rx) = mpsc::channel();
    let (c_tx, c_rx) = mpsc::channel();
    let bus = Arc::new(MockBus {
        host_events: h_tx,
        client_events: c_tx,
        mtu: clamp_payload_limit(mtu.max(0) as usize),
        host_adv: Mutex::new(None),
        client_adv: Mutex::new(None),
    });

    let host_backend: Arc<dyn BlePlatformBackend> = Arc::new(MockEndpoint {
        role: BleRole::Host,
        topology,
        bus: Arc::clone(&bus),
        connected: AtomicBool::new(false),
    });
    let client_backend: Arc<dyn BlePlatformBackend> = Arc::new(MockEndpoint {
        role: BleRole::Client,
        topology,
        bus: Arc::clone(&bus),
        connected: AtomicBool::new(false),
    });

    let host_outputs = Arc::new(Mutex::new(Vec::<String>::new()));
    let client_outputs = Arc::new(Mutex::new(Vec::<String>::new()));
    let ho = Arc::clone(&host_outputs);
    let co = Arc::clone(&client_outputs);

    let host = SwiftHostEngine::new(
        host_backend,
        topology,
        0x51A6_E101,
        move |j| ho.lock().unwrap().push(j),
        |_| {},
    )
    .ok_or("failed to create SwiftHostEngine")?;

    let client = SwiftClientEngine::new(
        client_backend,
        topology,
        0x51A6_E202,
        move |j| co.lock().unwrap().push(j),
        |_| {},
    )
    .ok_or("failed to create SwiftClientEngine")?;

    let code = host
        .create_room("SelfTest Host")
        .map_err(|e| format!("create_room failed: {e}"))?;
    let expected_uuid = service_uuid(&code, topology).ok_or("service_uuid failed")?;
    let encoded_meta = encode_room_meta(topology, "SelfTest Host").ok_or("encode_room_meta failed")?;
    let (decoded_topo, decoded_name) = decode_room_meta(&encoded_meta).ok_or("decode_room_meta failed")?;
    if decoded_topo != topology || decoded_name != "SelfTest Host" {
        return Err("RoomMeta round-trip mismatch".to_owned());
    }

    match topology {
        BleTopology::HostPeripheral => {
            client
                .start_discovery(&code, None)
                .map_err(|e| format!("start_discovery failed: {e}"))?;
        }
        BleTopology::HostCentral => {
            client
                .join(&code, "SelfTest Member", 0)
                .map_err(|e| format!("direction-b join failed: {e}"))?;
        }
    }

    let drain = |host: &SwiftHostEngine,
                 client: &SwiftClientEngine,
                 h_rx: &Receiver<BlePlatformEvent>,
                 c_rx: &Receiver<BlePlatformEvent>,
                 code: &str| {
        for _ in 0..32 {
            let mut progressed = false;
            while let Ok(ev) = h_rx.try_recv() {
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
            while let Ok(ev) = c_rx.try_recv() {
                progressed = true;
                match ev {
                    BlePlatformEvent::PeerDiscovered {
                        peer_id,
                        meta_bytes,
                        ..
                    } => {
                        client.on_discover(peer_id, &meta_bytes);
                        let _ = client.join(code, "SelfTest Member", peer_id);
                    }
                    BlePlatformEvent::PeerConnected { peer_id, .. } => client.on_connect(peer_id),
                    BlePlatformEvent::PeerDisconnected { peer_id, .. } => client.on_disconnect(peer_id, false),
                    BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
                        client.on_fragment(peer_id, &bytes)
                    }
                    BlePlatformEvent::ReadyToWrite { .. } => client.on_ready_to_write(),
                    BlePlatformEvent::AdapterStateChanged(st) => client.on_adapter_state(st),
                    BlePlatformEvent::ScanningStopped { reason } => client.on_scan_stopped(reason),
                    BlePlatformEvent::AdvertisingFailed { reason } => client.on_advertising_failed(reason),
                    BlePlatformEvent::Log(_) => {}
                }
            }
            if !progressed {
                break;
            }
        }
    };

    drain(&host, &client, &h_rx, &c_rx, &code);
    let st: Value = serde_json::from_str(&client.status_json()).map_err(|e| e.to_string())?;
    if st["stage"] != "inRoom" {
        return Err(format!(
            "{}: expected client stage=inRoom, got {}",
            topology.label(),
            st
        ));
    }

    host.set_ready(true);
    client.set_ready(true);
    drain(&host, &client, &h_rx, &c_rx, &code);

    host.start_match();
    drain(&host, &client, &h_rx, &c_rx, &code);
    let armed = client_outputs
        .lock()
        .unwrap()
        .iter()
        .any(|s| s.contains("\"event\":\"matchArmed\""));
    if !armed {
        return Err(format!("{}: client did not receive matchArmed", topology.label()));
    }

    // Fail-closed disconnect must immediately yield disableAndAbort on client.
    client.on_disconnect(0, false);
    let aborted = client_outputs
        .lock()
        .unwrap()
        .iter()
        .any(|s| s.contains("\"kind\":\"disableAndAbort\""));
    if !aborted {
        return Err(format!(
            "{}: client did not emit disableAndAbort on disconnect",
            topology.label()
        ));
    }

    host.close_room();
    if emit_event {
        emit_jsonl(json!({
            "type": "selfTestPass",
            "topology": topology.label(),
            "roomCode": code,
            "serviceUUID": expected_uuid,
        }));
    }
    Ok(())
}

fn run_self_test() -> i32 {
    for topo in [BleTopology::HostPeripheral, BleTopology::HostCentral] {
        if let Err(err) = run_mock_topology(topo) {
            eprintln!("self-test FAILED: {err}");
            return 1;
        }
    }
    0
}

fn run_relay_self_test(args: &[String]) -> i32 {
    let mtu: usize = parse_flag_value(args, "--mtu")
        .and_then(|s| s.parse().ok())
        .unwrap_or(BT_SAR_BOUNDED_BLE_MTU);
    let clamped_mtu = clamp_payload_limit(mtu) as usize;
    let seed: u64 = parse_flag_value(args, "--seed")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0x5EED_2026);
    let topologies: Vec<BleTopology> = match parse_flag_value(args, "--topology") {
        None => vec![BleTopology::HostPeripheral, BleTopology::HostCentral],
        Some(raw) if raw.eq_ignore_ascii_case("both") => {
            vec![BleTopology::HostPeripheral, BleTopology::HostCentral]
        }
        Some(raw) => match BleTopology::from_cli_str(&raw) {
            Some(t) => vec![t],
            None => {
                eprintln!("invalid --topology value: {raw} (expected a|b|both)");
                return 2;
            }
        },
    };

    // 1. Run pure-Rust MSRM v2 priority relay + deterministic fault-injection battery.
    let report = run_msrm_v2_relay_self_test(seed, clamped_mtu);
    if !report.all_passed() {
        emit_jsonl(json!({
            "type": "relaySelfTestFail",
            "stage": "msrmV2Relay",
            "report": report,
        }));
        return 1;
    }

    // 2. Run real DSCoreBluetoothProtoFFI SAR round-trips across requested topologies at both
    //    bounded MTU and 20B minimum fallback MTU.
    let mut ffi_checks = Vec::new();
    for topo in &topologies {
        for check_mtu in [clamped_mtu as i32, BT_SAR_MIN_PAYLOAD_MTU as i32] {
            if let Err(err) = run_mock_topology_with_mtu(*topo, check_mtu, false) {
                emit_jsonl(json!({
                    "type": "relaySelfTestFail",
                    "stage": "swiftFfiSar",
                    "topology": topo.label(),
                    "mtu": check_mtu,
                    "detail": err,
                }));
                return 1;
            }
            ffi_checks.push(json!({
                "topology": topo.label(),
                "mtu": check_mtu,
                "passed": true,
            }));
        }
    }

    emit_jsonl(json!({
        "type": "relaySelfTestPass",
        "prototypeOnly": true,
        "hardwareVerified": false,
        "physicalWindowsBle552Verified": false,
        "realRobotSafetyVerified": false,
        "seed": seed,
        "boundedMtu": clamped_mtu,
        "minimumMtu": BT_SAR_MIN_PAYLOAD_MTU,
        "scenarioCount": report.scenarios.len(),
        "scenarios": report.scenarios,
        "ffiSarChecks": ffi_checks,
    }));
    0
}

// ============================================================================
// Real BLE Host session
// ============================================================================

fn run_host(args: &[String]) -> i32 {
    let topology = parse_flag_value(args, "--topology")
        .and_then(|s| BleTopology::from_cli_str(&s))
        .unwrap_or(BleTopology::HostPeripheral);
    let name = parse_flag_value(args, "--name").unwrap_or_else(|| "MDS Host".to_owned());
    let seed: u64 = parse_flag_value(args, "--seed")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let duration_secs: f64 = parse_flag_value(args, "--duration")
        .and_then(|s| s.parse().ok())
        .unwrap_or(30.0);
    let auto_start = has_flag(args, "--auto-start");
    let auto_start_delay: f64 = parse_flag_value(args, "--auto-start-delay")
        .and_then(|s| s.parse().ok())
        .unwrap_or(1.0);
    let auto_abort_after: Option<f64> =
        parse_flag_value(args, "--auto-abort-after").and_then(|s| s.parse().ok());
    let auto_close_after: Option<f64> =
        parse_flag_value(args, "--auto-close-after").and_then(|s| s.parse().ok());
    let auto_secs: Option<i32> =
        parse_flag_value(args, "--auto-secs").and_then(|s| s.parse().ok());
    let teleop_secs: Option<i32> =
        parse_flag_value(args, "--teleop-secs").and_then(|s| s.parse().ok());
    let endgame_secs: Option<i32> =
        parse_flag_value(args, "--endgame-secs").and_then(|s| s.parse().ok());

    let started = Instant::now();
    let (tx, rx) = mpsc::channel();
    let backend = match create_backend(BleRole::Host, topology, tx) {
        Ok(b) => b,
        Err(e) => {
            emit_jsonl(json!({"side": "host", "type": "error", "detail": e}));
            return 1;
        }
    };

    let started_out = started;
    let started_ev = started;
    let engine = match SwiftHostEngine::new(
        Arc::clone(&backend),
        topology,
        seed,
        move |j| {
            let parsed: Value = serde_json::from_str(&j).unwrap_or(Value::String(j));
            emit_jsonl(json!({
                "ts_ms": started_out.elapsed().as_secs_f64() * 1000.0,
                "side": "host",
                "type": "output",
                "payload": parsed
            }));
        },
        move |j| {
            let parsed: Value = serde_json::from_str(&j).unwrap_or(Value::String(j));
            emit_jsonl(json!({
                "ts_ms": started_ev.elapsed().as_secs_f64() * 1000.0,
                "side": "host",
                "type": "engineEvent",
                "payload": parsed
            }));
        },
    ) {
        Some(e) => e,
        None => {
            emit_jsonl(json!({"side": "host", "type": "error", "detail": "SwiftHostEngine::new returned null"}));
            backend.shutdown();
            return 1;
        }
    };

    let room_code = match engine.create_room(&name) {
        Ok(c) => c,
        Err(rc) => {
            emit_jsonl(json!({
                "side": "host",
                "type": "error",
                "detail": format!("create_room failed (rc={rc}, adapter={:?})", backend.adapter_state())
            }));
            backend.shutdown();
            return 1;
        }
    };
    let uuid = service_uuid(&room_code, topology).unwrap_or_default();

    // Optional short match phases for Stage P1 lifecycle test (MatchRoomPhase: 0=auto, 1=teleop, 2=endgame).
    if let Some(s) = auto_secs {
        engine.set_duration(0, s);
    }
    if let Some(s) = teleop_secs {
        engine.set_duration(1, s);
    }
    if let Some(s) = endgame_secs {
        engine.set_duration(2, s);
    }
    engine.set_ready(true);

    emit_jsonl(json!({
        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
        "side": "host",
        "type": "roomCreated",
        "roomCode": room_code,
        "topology": topology.label(),
        "serviceUUID": uuid,
        "canActivelyDisconnectPeer": backend.can_actively_disconnect_peer(),
    }));

    let mut last_step = Instant::now();
    let mut member_ready_since: Option<Instant> = None;
    let mut match_started_at: Option<Instant> = None;
    let mut did_abort = false;
    let mut did_close = false;
    let mut peer_mtus: HashMap<u64, i32> = HashMap::new();
    let mut frags_rx: u64 = 0;
    let mut bytes_rx: u64 = 0;

    while started.elapsed().as_secs_f64() < duration_secs && !did_close {
        match rx.recv_timeout(Duration::from_millis(10)) {
            Ok(ev) => match ev {
                BlePlatformEvent::AdapterStateChanged(st) => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "adapterState",
                        "state": format!("{st:?}")
                    }));
                    engine.on_adapter_state(st);
                }
                BlePlatformEvent::PeerDiscovered {
                    peer_id,
                    meta_bytes,
                    rssi,
                } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "peerDiscovered",
                        "peerID": peer_id,
                        "metaLen": meta_bytes.len(),
                        "rssi": rssi
                    }));
                    engine.on_discover(peer_id, &meta_bytes);
                }
                BlePlatformEvent::PeerConnected {
                    peer_id,
                    mtu_payload,
                } => {
                    peer_mtus.insert(peer_id, mtu_payload);
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "peerConnected",
                        "peerID": peer_id,
                        "mtuPayload": mtu_payload
                    }));
                    engine.on_connect(peer_id);
                }
                BlePlatformEvent::PeerDisconnected { peer_id, reason } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "peerDisconnected",
                        "peerID": peer_id,
                        "reason": reason
                    }));
                    engine.on_disconnect(peer_id);
                }
                BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
                    frags_rx += 1;
                    bytes_rx += bytes.len() as u64;
                    engine.on_fragment(peer_id, &bytes);
                }
                BlePlatformEvent::ReadyToWrite { peer_id } => {
                    engine.on_ready_to_write(peer_id);
                }
                BlePlatformEvent::ScanningStopped { reason } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "scanningStopped",
                        "reason": reason.label(),
                    }));
                    engine.on_scan_stopped(reason);
                }
                BlePlatformEvent::AdvertisingFailed { reason } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "advertisingFailed",
                        "reason": reason.label(),
                    }));
                    engine.on_advertising_failed(reason);
                }
                BlePlatformEvent::Log(msg) => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "host",
                        "type": "log",
                        "message": msg
                    }));
                }
            },
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }

        if last_step.elapsed() >= Duration::from_millis(25) {
            last_step = Instant::now();
            engine.step();

            if auto_start && match_started_at.is_none() {
                if let Ok(st) = serde_json::from_str::<Value>(&engine.status_json()) {
                    let members = st["members"].as_array();
                    let has_ready_guest = members
                        .map(|arr| {
                            arr.iter().any(|m| {
                                !m["isHost"].as_bool().unwrap_or(true)
                                    && m["isConnected"].as_bool().unwrap_or(false)
                                    && m["isReady"].as_bool().unwrap_or(false)
                            })
                        })
                        .unwrap_or(false);
                    if has_ready_guest {
                        let since = *member_ready_since.get_or_insert_with(Instant::now);
                        if since.elapsed().as_secs_f64() >= auto_start_delay {
                            emit_jsonl(json!({
                                "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                                "side": "host",
                                "type": "action",
                                "action": "startMatch"
                            }));
                            engine.start_match();
                            match_started_at = Some(Instant::now());
                        }
                    } else {
                        member_ready_since = None;
                    }
                }
            }

            if let Some(m_at) = match_started_at {
                if let Some(abort_s) = auto_abort_after {
                    if !did_abort && m_at.elapsed().as_secs_f64() >= abort_s {
                        did_abort = true;
                        emit_jsonl(json!({
                            "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                            "side": "host",
                            "type": "action",
                            "action": "abortMatch"
                        }));
                        engine.abort_match();
                    }
                }
                if let Some(close_s) = auto_close_after {
                    if !did_close && m_at.elapsed().as_secs_f64() >= close_s {
                        did_close = true;
                        emit_jsonl(json!({
                            "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                            "side": "host",
                            "type": "action",
                            "action": "closeRoom"
                        }));
                        engine.close_room();
                    }
                }
            }
        }
    }

    let final_status: Value =
        serde_json::from_str(&engine.status_json()).unwrap_or_else(|_| json!({}));
    if !did_close {
        engine.close_room();
    }
    backend.shutdown();

    emit_jsonl(json!({
        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
        "side": "host",
        "type": "summary",
        "roomCode": room_code,
        "topology": topology.label(),
        "peerMtus": peer_mtus,
        "fragmentsRx": frags_rx,
        "bytesRx": bytes_rx,
        "finalStatus": final_status
    }));
    0
}

// ============================================================================
// Real BLE Member session (with latency, arming, & disconnect benchmarks)
// ============================================================================

struct ClientBenchState {
    started: Instant,
    connected_at: Option<Instant>,
    joined_at: Option<Instant>,
    join_rtt_ms: Option<f64>,
    last_armed_at: Option<Instant>,
    arming_intervals_ms: Vec<f64>,
    disconnect_triggered_at: Option<Instant>,
    disconnect_to_disable_ms: Option<f64>,
    disable_and_abort_events: Vec<Value>,
    match_started_seen: bool,
    match_ended_seen: bool,
    outputs_total: u64,
}

fn run_join(args: &[String]) -> i32 {
    let topology = parse_flag_value(args, "--topology")
        .and_then(|s| BleTopology::from_cli_str(&s))
        .unwrap_or(BleTopology::HostPeripheral);
    let Some(code) = parse_flag_value(args, "--code") else {
        eprintln!("join requires --code <6digits>");
        return 2;
    };
    let name = parse_flag_value(args, "--name").unwrap_or_else(|| "MDS Member".to_owned());
    let seed: u64 = parse_flag_value(args, "--seed")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let duration_secs: f64 = parse_flag_value(args, "--duration")
        .and_then(|s| s.parse().ok())
        .unwrap_or(25.0);
    let auto_ready = has_flag(args, "--auto-ready");
    let ready_cycles: usize = parse_flag_value(args, "--ready-cycles")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let disconnect_after_ms: Option<u64> =
        parse_flag_value(args, "--disconnect-after-ms").and_then(|s| s.parse().ok());

    let started = Instant::now();
    let bench = Arc::new(Mutex::new(ClientBenchState {
        started,
        connected_at: None,
        joined_at: None,
        join_rtt_ms: None,
        last_armed_at: None,
        arming_intervals_ms: Vec::new(),
        disconnect_triggered_at: None,
        disconnect_to_disable_ms: None,
        disable_and_abort_events: Vec::new(),
        match_started_seen: false,
        match_ended_seen: false,
        outputs_total: 0,
    }));

    let (tx, rx) = mpsc::channel();
    let backend = match create_backend(BleRole::Client, topology, tx) {
        Ok(b) => b,
        Err(e) => {
            emit_jsonl(json!({"side": "client", "type": "error", "detail": e}));
            return 1;
        }
    };

    let bench_out = Arc::clone(&bench);
    let started_ev = started;
    let engine = match SwiftClientEngine::new(
        Arc::clone(&backend),
        topology,
        seed,
        move |j| {
            let now = Instant::now();
            let parsed: Value = serde_json::from_str(&j).unwrap_or(Value::String(j));
            let mut b = bench_out.lock().unwrap();
            b.outputs_total += 1;
            let kind = parsed["kind"].as_str().unwrap_or("");
            if kind == "disableAndAbort" {
                if let Some(dt) = b.disconnect_triggered_at {
                    if b.disconnect_to_disable_ms.is_none() {
                        b.disconnect_to_disable_ms = Some(now.duration_since(dt).as_secs_f64() * 1000.0);
                    }
                }
                b.disable_and_abort_events.push(parsed.clone());
            } else if kind == "local" {
                match parsed["event"].as_str().unwrap_or("") {
                    "joined" => {
                        b.joined_at = Some(now);
                        if let Some(c_at) = b.connected_at {
                            b.join_rtt_ms = Some(now.duration_since(c_at).as_secs_f64() * 1000.0);
                        }
                    }
                    "matchArmed" => {
                        if let Some(prev) = b.last_armed_at {
                            b.arming_intervals_ms
                                .push(now.duration_since(prev).as_secs_f64() * 1000.0);
                        }
                        b.last_armed_at = Some(now);
                    }
                    "matchStarted" => b.match_started_seen = true,
                    "matchEnded" => b.match_ended_seen = true,
                    _ => {}
                }
            }
            let ts_ms = b.started.elapsed().as_secs_f64() * 1000.0;
            drop(b);
            emit_jsonl(json!({
                "ts_ms": ts_ms,
                "side": "client",
                "type": "output",
                "payload": parsed
            }));
        },
        move |j| {
            let parsed: Value = serde_json::from_str(&j).unwrap_or(Value::String(j));
            emit_jsonl(json!({
                "ts_ms": started_ev.elapsed().as_secs_f64() * 1000.0,
                "side": "client",
                "type": "engineEvent",
                "payload": parsed
            }));
        },
    ) {
        Some(e) => e,
        None => {
            emit_jsonl(json!({"side": "client", "type": "error", "detail": "SwiftClientEngine::new returned null"}));
            backend.shutdown();
            return 1;
        }
    };

    let uuid = service_uuid(&code, topology).unwrap_or_default();
    emit_jsonl(json!({
        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
        "side": "client",
        "type": "starting",
        "roomCode": code,
        "topology": topology.label(),
        "serviceUUID": uuid
    }));

    match topology {
        BleTopology::HostPeripheral => {
            if let Err(rc) = engine.start_discovery(&code, None) {
                emit_jsonl(json!({"side": "client", "type": "error", "detail": format!("start_discovery failed rc={rc}")}));
                backend.shutdown();
                return 1;
            }
        }
        BleTopology::HostCentral => {
            if let Err(rc) = engine.join(&code, &name, 0) {
                emit_jsonl(json!({"side": "client", "type": "error", "detail": format!("direction-b join failed rc={rc}")}));
                backend.shutdown();
                return 1;
            }
        }
    }

    let mut discovery_ms: Option<f64> = None;
    let mut connect_ms: Option<f64> = None;
    let mut negotiated_mtu: Option<i32> = None;
    let mut connected_peer: Option<u64> = None;
    let mut join_requested = topology == BleTopology::HostCentral;
    let mut frags_rx: u64 = 0;
    let mut bytes_rx: u64 = 0;

    // Ready RTT ping-pong measurement state
    let mut completed_cycles: usize = 0;
    let mut pending_ready_target: Option<(bool, Instant)> = None;
    let mut ready_rtts_ms: Vec<f64> = Vec::new();
    let mut final_auto_ready_sent = false;
    let mut manual_disconnect_sent = false;
    let mut last_step = Instant::now();
    let last_peer_id = AtomicU64::new(0);

    while started.elapsed().as_secs_f64() < duration_secs {
        match rx.recv_timeout(Duration::from_millis(5)) {
            Ok(ev) => match ev {
                BlePlatformEvent::AdapterStateChanged(st) => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "adapterState",
                        "state": format!("{st:?}")
                    }));
                    engine.on_adapter_state(st);
                }
                BlePlatformEvent::PeerDiscovered {
                    peer_id,
                    meta_bytes,
                    rssi,
                } => {
                    if discovery_ms.is_none() {
                        discovery_ms = Some(started.elapsed().as_secs_f64() * 1000.0);
                    }
                    let decoded = decode_room_meta(&meta_bytes);
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "peerDiscovered",
                        "peerID": peer_id,
                        "rssi": rssi,
                        "hostName": decoded.as_ref().map(|(_, n)| n.as_str()),
                        "discoveryMs": discovery_ms
                    }));
                    engine.on_discover(peer_id, &meta_bytes);
                    if !join_requested {
                        join_requested = true;
                        let _ = engine.join(&code, &name, peer_id);
                    }
                }
                BlePlatformEvent::PeerConnected {
                    peer_id,
                    mtu_payload,
                } => {
                    let now = Instant::now();
                    if discovery_ms.is_none() {
                        discovery_ms = Some(now.duration_since(started).as_secs_f64() * 1000.0);
                    }
                    if connect_ms.is_none() {
                        connect_ms = Some(now.duration_since(started).as_secs_f64() * 1000.0);
                    }
                    negotiated_mtu = Some(mtu_payload);
                    connected_peer = Some(peer_id);
                    last_peer_id.store(peer_id, Ordering::Relaxed);
                    bench.lock().unwrap().connected_at = Some(now);
                    emit_jsonl(json!({
                        "ts_ms": now.duration_since(started).as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "peerConnected",
                        "peerID": peer_id,
                        "mtuPayload": mtu_payload,
                        "connectMs": connect_ms
                    }));
                    engine.on_connect(peer_id);
                }
                BlePlatformEvent::PeerDisconnected { peer_id, reason } => {
                    let now = Instant::now();
                    {
                        let mut b = bench.lock().unwrap();
                        if b.disconnect_triggered_at.is_none() {
                            b.disconnect_triggered_at = Some(now);
                        }
                    }
                    emit_jsonl(json!({
                        "ts_ms": now.duration_since(started).as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "peerDisconnected",
                        "peerID": peer_id,
                        "reason": reason
                    }));
                    engine.on_disconnect(peer_id, false);
                }
                BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
                    frags_rx += 1;
                    bytes_rx += bytes.len() as u64;
                    engine.on_fragment(peer_id, &bytes);
                    // Check immediately if a pending Ready RTT toggle just reflected in Host's snapshot!
                    if let Some((target_ready, sent_at)) = pending_ready_target {
                        if let Ok(st) = serde_json::from_str::<Value>(&engine.status_json()) {
                            if st["stage"] == "inRoom"
                                && st["isReady"].as_bool() == Some(target_ready)
                            {
                                let rtt = sent_at.elapsed().as_secs_f64() * 1000.0;
                                ready_rtts_ms.push(rtt);
                                completed_cycles += 1;
                                pending_ready_target = None;
                            }
                        }
                    }
                }
                BlePlatformEvent::ReadyToWrite { .. } => {
                    engine.on_ready_to_write();
                }
                BlePlatformEvent::ScanningStopped { reason } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "scanningStopped",
                        "reason": reason.label(),
                    }));
                    engine.on_scan_stopped(reason);
                }
                BlePlatformEvent::AdvertisingFailed { reason } => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "advertisingFailed",
                        "reason": reason.label(),
                    }));
                    engine.on_advertising_failed(reason);
                }
                BlePlatformEvent::Log(msg) => {
                    emit_jsonl(json!({
                        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                        "side": "client",
                        "type": "log",
                        "message": msg
                    }));
                }
            },
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }

        if last_step.elapsed() >= Duration::from_millis(25) {
            last_step = Instant::now();
            engine.step();

            let joined_at = bench.lock().unwrap().joined_at;
            if let Some(j_at) = joined_at {
                // Run Ready RTT cycles first if requested.
                if completed_cycles < ready_cycles {
                    if pending_ready_target.is_none() {
                        let next_ready = (completed_cycles % 2) == 0;
                        pending_ready_target = Some((next_ready, Instant::now()));
                        engine.set_ready(next_ready);
                    } else if let Some((_, sent_at)) = pending_ready_target {
                        if sent_at.elapsed() > Duration::from_secs(3) {
                            // Timeout on single cycle; abort benchmark loop honestly.
                            pending_ready_target = None;
                            completed_cycles = ready_cycles;
                        }
                    }
                } else if auto_ready && !final_auto_ready_sent {
                    final_auto_ready_sent = true;
                    engine.set_ready(true);
                }

                // Optional local hard-link-drop test to measure exact disconnect -> disableAndAbort latency.
                if let Some(drop_ms) = disconnect_after_ms {
                    if !manual_disconnect_sent
                        && j_at.elapsed() >= Duration::from_millis(drop_ms)
                    {
                        manual_disconnect_sent = true;
                        let pid = connected_peer.unwrap_or_else(|| last_peer_id.load(Ordering::Relaxed));
                        bench.lock().unwrap().disconnect_triggered_at = Some(Instant::now());
                        emit_jsonl(json!({
                            "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
                            "side": "client",
                            "type": "action",
                            "action": "forceCloseLink",
                            "peerID": pid
                        }));
                        backend.close_link(pid);
                        // For Peripheral backends that cannot force-disconnect Central locally, also notify engine drop.
                        if topology == BleTopology::HostCentral {
                            engine.on_disconnect(pid, false);
                        }
                    }
                }
            }
        }
    }

    let final_status: Value =
        serde_json::from_str(&engine.status_json()).unwrap_or_else(|_| json!({}));
    engine.leave();
    backend.shutdown();

    let b = bench.lock().unwrap();
    let rtt_summary = LatencySummary::from_samples_ms(&ready_rtts_ms);
    let arming_summary = LatencySummary::from_samples_ms(&b.arming_intervals_ms);
    emit_jsonl(json!({
        "ts_ms": started.elapsed().as_secs_f64() * 1000.0,
        "side": "client",
        "type": "summary",
        "roomCode": code,
        "topology": topology.label(),
        "discoveryMs": discovery_ms,
        "connectMs": connect_ms,
        "joinRttMs": b.join_rtt_ms,
        "negotiatedMtuPayload": negotiated_mtu,
        "readyRttSummary": rtt_summary,
        "armingIntervalSummary": arming_summary,
        "matchStartedSeen": b.match_started_seen,
        "matchEndedSeen": b.match_ended_seen,
        "disableAndAbortCount": b.disable_and_abort_events.len(),
        "disconnectToDisableMs": b.disconnect_to_disable_ms,
        "fragmentsRx": frags_rx,
        "bytesRx": bytes_rx,
        "outputsTotal": b.outputs_total,
        "finalStatus": final_status
    }));
    0
}
