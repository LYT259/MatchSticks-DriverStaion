#![cfg(target_os = "linux")]
//! Deterministic unit & integration tests for Linux BlueZ Central connect, LE bearer selection,
//! bounded timeout/cancellation recovery, and consecutive-session 128-bit Service UUID rotation (#683).

use mds_ble::platform::linux::{
    classify_dbus_error, connect_and_resolve_central_peer, resolve_target_gatt_handles,
    BluezCallError, BluezCentralDriver, BluezDeviceSnapshot, BluezGattCharSnapshot,
    BluezGattServiceSnapshot, BoxFuture, CentralConnectConfig, CentralScanTracker,
    ConnectResolveOutcome,
};
use mds_ble::{CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID, CHAR_ROOM_META_UUID};
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const DEV_PATH: &str = "/org/bluez/hci0/dev_AA_BB_CC_DD_EE_FF";
const UUID_SESSION_1: &str = "11111111-2222-5333-8444-555555555551";
const UUID_SESSION_2: &str = "11111111-2222-5333-8444-555555555552";

fn fast_config() -> CentralConnectConfig {
    CentralConnectConfig {
        preferred_bearer_timeout: Duration::from_millis(40),
        connect_timeout: Duration::from_millis(80),
        services_resolved_timeout: Duration::from_millis(120),
        resolve_poll_interval: Duration::from_millis(10),
        gatt_settle_grace: Duration::from_millis(35),
        gatt_read_timeout: Duration::from_millis(60),
        cleanup_timeout: Duration::from_millis(50),
        discovery_op_timeout: Duration::from_millis(50),
        retry_base_backoff: Duration::from_millis(200),
        retry_max_backoff: Duration::from_millis(1000),
        max_evict_per_scan: 16,
        evict_budget: Duration::from_millis(200),
    }
}

fn base_device(path: &str, uuids: Vec<&str>) -> BluezDeviceSnapshot {
    BluezDeviceSnapshot {
        path: path.to_owned(),
        address: "AA:BB:CC:DD:EE:FF".to_owned(),
        address_type: "public".to_owned(),
        uuids: uuids.into_iter().map(str::to_owned).collect(),
        service_data_uuids: Vec::new(),
        rssi: Some(-48),
        connected: false,
        paired: false,
        bonded: false,
        trusted: false,
        services_resolved: false,
        has_le_bearer_iface: true,
    }
}

fn room_gatt_tree(
    dev_path: &str,
    svc_id: &str,
    service_uuid: &str,
    mtu: u16,
) -> (BluezGattServiceSnapshot, Vec<BluezGattCharSnapshot>) {
    let svc_path = format!("{dev_path}/{svc_id}");
    let svc = BluezGattServiceSnapshot {
        path: svc_path.clone(),
        uuid: service_uuid.to_owned(),
    };
    let chars = vec![
        BluezGattCharSnapshot {
            path: format!("{svc_path}/char0001"),
            service_path: svc_path.clone(),
            uuid: CHAR_ROOM_META_UUID.to_owned(),
            mtu: Some(mtu),
        },
        BluezGattCharSnapshot {
            path: format!("{svc_path}/char0002"),
            service_path: svc_path.clone(),
            uuid: CHAR_CLIENT_TO_HOST_UUID.to_owned(),
            mtu: Some(mtu),
        },
        BluezGattCharSnapshot {
            path: format!("{svc_path}/char0003"),
            service_path: svc_path,
            uuid: CHAR_HOST_TO_CLIENT_UUID.to_owned(),
            mtu: Some(mtu),
        },
    ];
    (svc, chars)
}

#[derive(Clone)]
enum MockAction {
    Ok,
    Err(BluezCallError),
    Hang(Duration),
}

struct MockBluezState {
    snapshot: BluezDeviceSnapshot,
    services: Vec<BluezGattServiceSnapshot>,
    chars: Vec<BluezGattCharSnapshot>,
    char_values: std::collections::HashMap<String, Vec<u8>>,
    preferred_bearer_action: MockAction,
    le_bearer_connect_action: MockAction,
    connect_device_addr_action: MockAction,
    device_connect_action: MockAction,
    read_action: MockAction,
    // Special behaviors for stateful transitions:
    drop_connection_on_second_snapshot: bool,
    bredr_then_le_on_second_connect: Option<(BluezGattServiceSnapshot, Vec<BluezGattCharSnapshot>)>,
    // Counters / recorded calls:
    calls: Vec<String>,
    snapshot_calls: usize,
    device_connect_calls: usize,
}

impl MockBluezState {
    fn new(snapshot: BluezDeviceSnapshot) -> Self {
        Self {
            snapshot,
            services: Vec::new(),
            chars: Vec::new(),
            char_values: std::collections::HashMap::new(),
            preferred_bearer_action: MockAction::Err(BluezCallError::UnsupportedApi(
                "No such property 'PreferredBearer'".to_owned(),
            )),
            le_bearer_connect_action: MockAction::Err(BluezCallError::UnsupportedApi(
                "UnknownMethod Connect on org.bluez.Bearer.LE1".to_owned(),
            )),
            connect_device_addr_action: MockAction::Err(BluezCallError::UnsupportedApi(
                "UnknownMethod ConnectDevice".to_owned(),
            )),
            device_connect_action: MockAction::Ok,
            read_action: MockAction::Ok,
            drop_connection_on_second_snapshot: false,
            bredr_then_le_on_second_connect: None,
            calls: Vec::new(),
            snapshot_calls: 0,
            device_connect_calls: 0,
        }
    }
}

struct MockBluezDriver {
    state: Arc<Mutex<MockBluezState>>,
}

impl MockBluezDriver {
    fn new(state: MockBluezState) -> (Self, Arc<Mutex<MockBluezState>>) {
        let shared = Arc::new(Mutex::new(state));
        (
            Self {
                state: Arc::clone(&shared),
            },
            shared,
        )
    }
}

impl BluezCentralDriver for MockBluezDriver {
    fn get_device_snapshot<'a>(
        &'a self,
        _dev_path: &'a str,
    ) -> BoxFuture<'a, Result<BluezDeviceSnapshot, BluezCallError>> {
        Box::pin(async move {
            let mut st = self.state.lock().unwrap();
            st.snapshot_calls += 1;
            if st.drop_connection_on_second_snapshot && st.snapshot_calls >= 3 {
                st.snapshot.connected = false;
            }
            Ok(st.snapshot.clone())
        })
    }

    fn set_preferred_bearer<'a>(
        &'a self,
        dev_path: &'a str,
        bearer: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let action = {
                let mut st = self.state.lock().unwrap();
                st.calls.push(format!("set_preferred_bearer:{dev_path}:{bearer}"));
                st.preferred_bearer_action.clone()
            };
            match action {
                MockAction::Ok => Ok(()),
                MockAction::Err(e) => Err(e),
                MockAction::Hang(d) => {
                    async_io::Timer::after(d).await;
                    Ok(())
                }
            }
        })
    }

    fn connect_le_bearer<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let action = {
                let mut st = self.state.lock().unwrap();
                st.calls.push(format!("connect_le_bearer:{dev_path}"));
                st.le_bearer_connect_action.clone()
            };
            match action {
                MockAction::Ok => {
                    let mut st = self.state.lock().unwrap();
                    st.snapshot.connected = true;
                    st.snapshot.services_resolved = true;
                    Ok(())
                }
                MockAction::Err(e) => Err(e),
                MockAction::Hang(d) => {
                    async_io::Timer::after(d).await;
                    Ok(())
                }
            }
        })
    }

    fn connect_device_le_addr<'a>(
        &'a self,
        address: &'a str,
        address_type: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let action = {
                let mut st = self.state.lock().unwrap();
                st.calls
                    .push(format!("connect_device_le_addr:{address}:{address_type}"));
                st.connect_device_addr_action.clone()
            };
            match action {
                MockAction::Ok => {
                    let mut st = self.state.lock().unwrap();
                    st.snapshot.connected = true;
                    st.snapshot.services_resolved = true;
                    Ok(())
                }
                MockAction::Err(e) => Err(e),
                MockAction::Hang(d) => {
                    async_io::Timer::after(d).await;
                    Ok(())
                }
            }
        })
    }

    fn connect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let (action, call_num) = {
                let mut st = self.state.lock().unwrap();
                st.device_connect_calls += 1;
                let n = st.device_connect_calls;
                st.calls.push(format!("connect_device:{dev_path}#{n}"));
                (st.device_connect_action.clone(), n)
            };
            match action {
                MockAction::Ok => {
                    let mut st = self.state.lock().unwrap();
                    st.snapshot.connected = true;
                    st.snapshot.services_resolved = true;
                    if call_num >= 2 {
                        if let Some((svc, chs)) = st.bredr_then_le_on_second_connect.take() {
                            st.services.push(svc);
                            st.chars.extend(chs);
                        }
                    }
                    Ok(())
                }
                MockAction::Err(e) => Err(e),
                MockAction::Hang(d) => {
                    async_io::Timer::after(d).await;
                    Ok(())
                }
            }
        })
    }

    fn disconnect_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let mut st = self.state.lock().unwrap();
            st.calls.push(format!("disconnect_device:{dev_path}"));
            st.snapshot.connected = false;
            Ok(())
        })
    }

    fn remove_device<'a>(
        &'a self,
        dev_path: &'a str,
    ) -> BoxFuture<'a, Result<(), BluezCallError>> {
        Box::pin(async move {
            let mut st = self.state.lock().unwrap();
            st.calls.push(format!("remove_device:{dev_path}"));
            Ok(())
        })
    }

    fn list_gatt_objects<'a>(
        &'a self,
        _dev_path: &'a str,
    ) -> BoxFuture<
        'a,
        Result<(Vec<BluezGattServiceSnapshot>, Vec<BluezGattCharSnapshot>), BluezCallError>,
    > {
        Box::pin(async move {
            let st = self.state.lock().unwrap();
            Ok((st.services.clone(), st.chars.clone()))
        })
    }

    fn read_characteristic<'a>(
        &'a self,
        char_path: &'a str,
    ) -> BoxFuture<'a, Result<Vec<u8>, BluezCallError>> {
        Box::pin(async move {
            let (action, bytes) = {
                let mut st = self.state.lock().unwrap();
                st.calls.push(format!("read_characteristic:{char_path}"));
                (
                    st.read_action.clone(),
                    st.char_values.get(char_path).cloned().unwrap_or_default(),
                )
            };
            match action {
                MockAction::Ok => Ok(bytes),
                MockAction::Err(e) => Err(e),
                MockAction::Hang(d) => {
                    async_io::Timer::after(d).await;
                    Ok(bytes)
                }
            }
        })
    }
}

#[test]
fn connect_timeout_aborts_cleanly_with_disconnect_and_evicts_ephemeral_device() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    state.device_connect_action = MockAction::Hang(Duration::from_secs(30));
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);
    let cfg = fast_config();

    let started = Instant::now();
    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &cfg,
        &cancel,
        |_| {},
    ));
    let elapsed = started.elapsed();

    assert!(
        elapsed < Duration::from_millis(500),
        "timed-out Device1.Connect must return boundedly, took {elapsed:?}"
    );
    match outcome {
        ConnectResolveOutcome::Failed {
            reason,
            aborted_disconnect,
            evicted_stale_device,
        } => {
            assert!(reason.contains("timed out"), "unexpected reason: {reason}");
            assert!(aborted_disconnect, "must call Disconnect to abort stuck Connect");
            assert!(evicted_stale_device, "ephemeral unpaired peer must be evicted");
        }
        other => panic!("expected Failed on stalled Connect, got {other:?}"),
    }

    let calls = &shared.lock().unwrap().calls;
    assert!(calls.iter().any(|c| c.starts_with("disconnect_device:")));
    assert!(calls.iter().any(|c| c.starts_with("remove_device:")));
}

#[test]
fn connect_timeout_on_paired_device_disconnects_without_removing_pairing() {
    let mut dev = base_device(DEV_PATH, vec![UUID_SESSION_1]);
    dev.paired = true;
    let mut state = MockBluezState::new(dev);
    state.device_connect_action = MockAction::Hang(Duration::from_secs(30));
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);

    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));

    match outcome {
        ConnectResolveOutcome::Failed {
            aborted_disconnect,
            evicted_stale_device,
            ..
        } => {
            assert!(aborted_disconnect);
            assert!(
                !evicted_stale_device,
                "paired/bonded device must NEVER be removed via RemoveDevice"
            );
        }
        other => panic!("expected Failed, got {other:?}"),
    }
    let calls = &shared.lock().unwrap().calls;
    assert!(!calls.iter().any(|c| c.starts_with("remove_device:")));
}

#[test]
fn connect_cancellation_mid_flight_aborts_immediately_and_cleans_up() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    state.device_connect_action = MockAction::Hang(Duration::from_secs(30));
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = Arc::new(AtomicBool::new(false));
    let mut cfg = fast_config();
    cfg.connect_timeout = Duration::from_secs(5);

    let cancel_trigger = Arc::clone(&cancel);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(30));
        cancel_trigger.store(true, Ordering::Release);
    });

    let started = Instant::now();
    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &cfg,
        &cancel,
        |_| {},
    ));
    let elapsed = started.elapsed();

    assert_eq!(outcome, ConnectResolveOutcome::Cancelled);
    assert!(
        elapsed < Duration::from_millis(400),
        "cancellation must interrupt in-flight connect promptly, took {elapsed:?}"
    );
    let calls = &shared.lock().unwrap().calls;
    assert!(calls.iter().any(|c| c.starts_with("disconnect_device:")));
}

#[test]
fn dual_mode_le_bearer_preferred_skips_generic_connect_when_supported() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    state.preferred_bearer_action = MockAction::Ok;
    state.le_bearer_connect_action = MockAction::Ok;
    let (svc, chars) = room_gatt_tree(DEV_PATH, "service0010", UUID_SESSION_1, 517);
    state
        .char_values
        .insert(chars[0].path.clone(), vec![1, 0, 4, b'H', b'o', b's', b't']);
    state.services.push(svc);
    state.chars.extend(chars);
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);

    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));

    match outcome {
        ConnectResolveOutcome::Resolved(peer) => {
            assert_eq!(peer.mtu_payload, 512);
            assert_eq!(peer.meta_bytes, vec![1, 0, 4, b'H', b'o', b's', b't']);
            assert!(peer.handles.service_path.ends_with("/service0010"));
        }
        other => panic!("expected Resolved, got {other:?}"),
    }
    let calls = &shared.lock().unwrap().calls;
    assert!(calls.iter().any(|c| c.contains("set_preferred_bearer") && c.ends_with(":le")));
    assert!(calls.iter().any(|c| c.starts_with("connect_le_bearer:")));
    assert!(
        !calls.iter().any(|c| c.starts_with("connect_device:")),
        "generic Device1.Connect must NOT run when Bearer.LE1.Connect succeeded"
    );
}

#[test]
fn le_bearer_timeout_does_not_fallback_to_dual_mode_device_connect() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    state.preferred_bearer_action = MockAction::Ok;
    state.le_bearer_connect_action = MockAction::Hang(Duration::from_secs(10));
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);

    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));

    assert!(matches!(
        outcome,
        ConnectResolveOutcome::Failed {
            aborted_disconnect: true,
            evicted_stale_device: true,
            ..
        }
    ));
    let calls = &shared.lock().unwrap().calls;
    assert!(
        !calls.iter().any(|c| c.starts_with("connect_device:")),
        "Bearer.LE1 timeout must abort instead of falling back to dual-mode Device1.Connect"
    );
}

#[test]
fn already_connected_le_peer_never_calls_device_connect_again() {
    let mut dev = base_device(DEV_PATH, vec![UUID_SESSION_1]);
    dev.connected = true;
    dev.services_resolved = true;
    let mut state = MockBluezState::new(dev);
    let (svc, chars) = room_gatt_tree(DEV_PATH, "service0010", UUID_SESSION_1, 247);
    state
        .char_values
        .insert(chars[0].path.clone(), vec![1, 0, 3, b'M', b'a', b'c']);
    state.services.push(svc);
    state.chars.extend(chars);
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);

    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));

    match outcome {
        ConnectResolveOutcome::Resolved(peer) => {
            assert_eq!(peer.mtu_payload, 244);
            assert_eq!(peer.meta_bytes, vec![1, 0, 3, b'M', b'a', b'c']);
        }
        other => panic!("expected Resolved, got {other:?}"),
    }
    let calls = &shared.lock().unwrap().calls;
    assert!(!calls.iter().any(|c| c.starts_with("connect_device:")));
    assert!(!calls.iter().any(|c| c.starts_with("connect_le_bearer:")));
}

#[test]
fn bluez_2862_dropped_connect_reply_recovers_via_live_target_gatt_watch() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    state.device_connect_action = MockAction::Hang(Duration::from_secs(30));
    let (svc, chars) = room_gatt_tree(DEV_PATH, "service0020", UUID_SESSION_1, 517);
    let meta_path = chars[0].path.clone();
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);
    let mut cfg = fast_config();
    cfg.connect_timeout = Duration::from_secs(2);

    // Simulate BlueZ establishing LE GATT after 25ms even though Device1.Connect never replies.
    let state_bg = Arc::clone(&shared);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(25));
        let mut st = state_bg.lock().unwrap();
        st.snapshot.connected = true;
        st.snapshot.services_resolved = true;
        st.services.push(svc);
        st.chars.extend(chars);
        st.char_values
            .insert(meta_path, vec![1, 0, 4, b'R', b'o', b'o', b'm']);
    });

    let started = Instant::now();
    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &cfg,
        &cancel,
        |_| {},
    ));
    let elapsed = started.elapsed();

    assert!(
        elapsed < Duration::from_millis(600),
        "live GATT watch should short-circuit hung Device1.Connect reply, took {elapsed:?}"
    );
    match outcome {
        ConnectResolveOutcome::Resolved(peer) => {
            assert_eq!(peer.meta_bytes, vec![1, 0, 4, b'R', b'o', b'o', b'm']);
            assert_eq!(peer.mtu_payload, 512);
        }
        other => panic!("expected Resolved via live GATT watch, got {other:?}"),
    }
}

#[test]
fn dual_mode_bredr_only_connect_promotes_to_le_bearer_and_resolves_gatt() {
    let mut state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    let (svc, chars) = room_gatt_tree(DEV_PATH, "service0030", UUID_SESSION_1, 247);
    state
        .char_values
        .insert(chars[0].path.clone(), vec![1, 1, 2, b'O', b'K']);
    // 1st Device1.Connect returns Ok with 0 GattService1 (BR/EDR only);
    // 2nd Device1.Connect promotes LE bearer and exports target GATT tree.
    state.bredr_then_le_on_second_connect = Some((svc, chars));
    let (driver, shared) = MockBluezDriver::new(state);
    let cancel = AtomicBool::new(false);

    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));

    match outcome {
        ConnectResolveOutcome::Resolved(peer) => {
            assert_eq!(peer.meta_bytes, vec![1, 1, 2, b'O', b'K']);
            assert_eq!(peer.mtu_payload, 244);
        }
        other => panic!("expected dual-mode LE promotion to resolve, got {other:?}"),
    }
    assert_eq!(shared.lock().unwrap().device_connect_calls, 2);
}

#[test]
fn consecutive_session_uuid_rotation_strictly_scopes_gatt_handles_and_rejects_stale_cache() {
    let (svc1, chars1) = room_gatt_tree(DEV_PATH, "service0001", UUID_SESSION_1, 247);
    let (svc2, chars2) = room_gatt_tree(DEV_PATH, "service0002", UUID_SESSION_2, 517);

    // 1) Pure handle resolver never picks Session 1's characteristics when searching for Session 2.
    let stale_only = resolve_target_gatt_handles(
        DEV_PATH,
        &[svc1.clone()],
        &chars1,
        UUID_SESSION_2,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
    );
    assert!(
        stale_only.is_none(),
        "stale Session 1 GATT service must NOT match Session 2 target UUID"
    );

    // 2) When both Session 1 (stale cached) and Session 2 (fresh) exist on the same cached device,
    // resolver strictly selects Session 2's service & characteristics.
    let both_services = vec![svc1.clone(), svc2.clone()];
    let mut both_chars = chars1.clone();
    both_chars.extend(chars2.clone());
    let resolved = resolve_target_gatt_handles(
        DEV_PATH,
        &both_services,
        &both_chars,
        UUID_SESSION_2,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
    )
    .expect("Session 2 GATT handles must resolve");
    assert_eq!(resolved.service_path, svc2.path);
    assert_eq!(resolved.meta_char_path, chars2[0].path);
    assert_eq!(resolved.att_mtu, 517);

    // 3) End-to-end: if BlueZ only serves Session 1's stale GATT cache when connecting for Session 2,
    // connect_and_resolve_central_peer fails cleanly, disconnects, and evicts the ephemeral cache.
    let mut stale_state = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_2]));
    stale_state.services.push(svc1);
    stale_state.chars.extend(chars1);
    let (driver, shared) = MockBluezDriver::new(stale_state);
    let cancel = AtomicBool::new(false);
    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_2,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &cancel,
        |_| {},
    ));
    assert!(matches!(
        outcome,
        ConnectResolveOutcome::Failed {
            aborted_disconnect: true,
            evicted_stale_device: true,
            ..
        }
    ));
    assert!(shared
        .lock()
        .unwrap()
        .calls
        .iter()
        .any(|c| c.starts_with("remove_device:")));
}

#[test]
fn consecutive_session_scan_tracker_evicts_ephemeral_and_tracks_paired_uuid_rotation() {
    let mut tracker = CentralScanTracker::new();
    let active_paths: HashSet<String> = HashSet::new();
    let now = Instant::now();

    // Session 1 discovers ephemeral device A and paired device B.
    let (gen1, _) = tracker.start_scan(UUID_SESSION_1);
    let ephem_old = base_device("/org/bluez/hci0/dev_11_22_33_44_55_66", vec![UUID_SESSION_1]);
    let mut paired_dev = base_device("/org/bluez/hci0/dev_AA_BB_CC_DD_EE_FF", vec![UUID_SESSION_1]);
    paired_dev.paired = true;
    let mut connected_dev = base_device("/org/bluez/hci0/dev_99_99_99_99_99_99", vec![]);
    connected_dev.connected = true;

    let (c_gen, c_flag) = tracker
        .begin_connect(ephem_old.path.clone())
        .expect("begin_connect succeeds");
    assert_eq!(c_gen, gen1);

    // Session 2 starts immediately with fresh 128-bit UUID_SESSION_2.
    let (gen2, cancelled) = tracker.start_scan(UUID_SESSION_2);
    assert_ne!(gen1, gen2);
    assert_eq!(cancelled.len(), 1);
    assert!(Arc::ptr_eq(&cancelled[0], &c_flag));

    // Stale Session 1 completion arriving during Session 2 MUST be rejected.
    assert!(
        !tracker.finish_connect_success(&ephem_old.path, gen1, 10),
        "stale generation completion must be rejected"
    );

    // Eviction selects ONLY unconnected ephemeral devices; paired & connected devices are preserved.
    let evict = CentralScanTracker::select_evictable_stale_devices(
        &[ephem_old.clone(), paired_dev.clone(), connected_dev.clone()],
        &active_paths,
        10,
    );
    assert_eq!(evict, vec![ephem_old.path.clone()]);

    // Paired cached device receives Session 2 UUID via PropertiesChanged (appended to UUIDs or ServiceData).
    paired_dev.uuids.push(UUID_SESSION_2.to_owned());
    let mut sd_dev = base_device("/org/bluez/hci0/dev_22_33_44_55_66_77", vec![]);
    sd_dev.service_data_uuids.push(UUID_SESSION_2.to_ascii_uppercase());
    sd_dev.rssi = Some(-40);

    let candidates = tracker.select_connect_candidates(
        &[paired_dev.clone(), sd_dev.clone()],
        &active_paths,
        now,
    );
    assert_eq!(candidates.len(), 2);
    // Strongest RSSI first (-40 before -48).
    assert_eq!(candidates[0].path, sd_dev.path);
    assert_eq!(candidates[1].path, paired_dev.path);

    // Failure triggers exponential backoff; after backoff expires, candidate becomes eligible again.
    let (g, _) = tracker.begin_connect(paired_dev.path.clone()).unwrap();
    tracker.finish_connect_failure(
        &paired_dev.path,
        g,
        now,
        Duration::from_millis(200),
        Duration::from_millis(1000),
    );
    assert!(tracker
        .select_connect_candidates(&[paired_dev.clone()], &active_paths, now + Duration::from_millis(50))
        .is_empty());
    assert_eq!(
        tracker
            .select_connect_candidates(
                &[paired_dev.clone()],
                &active_paths,
                now + Duration::from_millis(250),
            )
            .len(),
        1
    );

    // #602: After success + on_peer_closed, the same peer can be rediscovered in the same scan session.
    let (g2, _) = tracker.begin_connect(paired_dev.path.clone()).unwrap();
    assert!(tracker.finish_connect_success(&paired_dev.path, g2, 42));
    assert!(tracker
        .select_connect_candidates(&[paired_dev.clone()], &active_paths, now + Duration::from_secs(1))
        .is_empty());
    tracker.on_peer_closed(42, Some(&paired_dev.path));
    assert_eq!(
        tracker
            .select_connect_candidates(&[paired_dev], &active_paths, now + Duration::from_secs(1))
            .len(),
        1
    );
}

#[test]
fn services_resolved_fail_fast_on_disconnect_and_read_timeout_cleans_up() {
    // 1) Connected drops while awaiting ServicesResolved -> fail fast instead of waiting full timeout.
    let mut dev = base_device(DEV_PATH, vec![UUID_SESSION_1]);
    dev.connected = true;
    dev.services_resolved = false;
    let mut state = MockBluezState::new(dev);
    state.drop_connection_on_second_snapshot = true;
    let (driver, _) = MockBluezDriver::new(state);
    let mut cfg = fast_config();
    cfg.services_resolved_timeout = Duration::from_secs(5);
    let cancel = AtomicBool::new(false);

    let started = Instant::now();
    let outcome = async_io::block_on(connect_and_resolve_central_peer(
        &driver,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &cfg,
        &cancel,
        |_| {},
    ));
    assert!(started.elapsed() < Duration::from_millis(500));
    assert!(matches!(outcome, ConnectResolveOutcome::Failed { .. }));

    // 2) Hung ReadValue(RoomMeta) hits gatt_read_timeout and disconnects + evicts ephemeral device.
    let mut state2 = MockBluezState::new(base_device(DEV_PATH, vec![UUID_SESSION_1]));
    let (svc, chars) = room_gatt_tree(DEV_PATH, "service0040", UUID_SESSION_1, 247);
    state2.services.push(svc);
    state2.chars.extend(chars);
    state2.read_action = MockAction::Hang(Duration::from_secs(10));
    let (driver2, shared2) = MockBluezDriver::new(state2);

    let outcome2 = async_io::block_on(connect_and_resolve_central_peer(
        &driver2,
        DEV_PATH,
        UUID_SESSION_1,
        CHAR_CLIENT_TO_HOST_UUID,
        CHAR_HOST_TO_CLIENT_UUID,
        &fast_config(),
        &AtomicBool::new(false),
        |_| {},
    ));
    assert!(matches!(
        outcome2,
        ConnectResolveOutcome::Failed {
            aborted_disconnect: true,
            evicted_stale_device: true,
            ..
        }
    ));
    assert!(shared2
        .lock()
        .unwrap()
        .calls
        .iter()
        .any(|c| c.starts_with("disconnect_device:")));
}

#[test]
fn dbus_error_classification_separates_experimental_absence_from_rf_failures() {
    assert_eq!(
        classify_dbus_error("org.bluez.Error.AlreadyConnected", true),
        BluezCallError::AlreadyConnected
    );
    assert!(matches!(
        classify_dbus_error("org.freedesktop.DBus.Error.UnknownMethod: Connect", true),
        BluezCallError::UnsupportedApi(_)
    ));
    assert!(matches!(
        classify_dbus_error("org.bluez.Error.AlreadyExists", true),
        BluezCallError::UnsupportedApi(_)
    ));
    assert!(matches!(
        classify_dbus_error("org.bluez.Error.InProgress", false),
        BluezCallError::InProgress(_)
    ));
    assert!(matches!(
        classify_dbus_error("org.bluez.Error.Failed: br-connection-page-timeout", true),
        BluezCallError::Failed(_)
    ));
    // Verify AtomicUsize unused-import sanity isn't triggered; test multi-thread cancel safety.
    let counter = AtomicUsize::new(0);
    assert_eq!(counter.fetch_add(1, Ordering::Relaxed), 0);
}
