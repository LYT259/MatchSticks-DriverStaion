//! Integration tests for pure-Rust MSRM v2 framed relay, priority preemption, slow-peer
//! isolation, bounded memory, and deterministic fault injection (runs with both default
//! and `--no-default-features` across macOS, Linux, and Windows).

use mds_ble::msrm_v2::{
    decode_msrm_v2, encode_msrm_v2, BtSarError, BtSarFragmenter, FramePriority,
    MsrmV2AllianceStation, MsrmV2Body, MsrmV2Direction, MsrmV2Frame, MsrmV2MembershipId,
    MsrmV2Message, MsrmV2MessageKey, MsrmV2MessageKind, MsrmV2Phase, MsrmV2State,
    MsrmV2StationAssignment, RoomMetaV2, MsrmV2Capabilities, BT_SAR_BOUNDED_BLE_MTU,
    BT_SAR_MIN_PAYLOAD_MTU, MSRM_MAX_FRAME_SIZE,
};
use mds_ble::relay::{
    make_bulk_diagnostic_frame, make_emergency_frame, make_heartbeat_frame,
    run_msrm_v2_relay_self_test, EnqueueOutcome, FaultLoopbackBackend, FaultRule, MsrmV2Relay,
    PeerDropReason, RelayError, RelayEvent, RelayLimits,
};
use mds_ble::{BleAdapterState, BleTopology};

#[test]
fn emergency_preempts_bulk_and_critical_at_185b_and_20b_mtu() {
    for mtu in [BT_SAR_BOUNDED_BLE_MTU, BT_SAR_MIN_PAYLOAD_MTU] {
        const ROOM_ID: u64 = 0x9001;
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(0x100 + mtu as u64);
        backend.set_peer_mtu(1, mtu);
        tx.on_peer_connected(1, mtu).unwrap();
        rx.on_peer_connected(1, mtu).unwrap();

        // Queue bulk frames up to 1024B ceiling + critical heartbeats, then an Emergency incident.
        for i in 1..=6u64 {
            let bulk = make_bulk_diagnostic_frame(ROOM_ID, 1, i, 954, (i as u8) ^ 0xA5);
            assert_eq!(encode_msrm_v2(&bulk).unwrap().len(), MSRM_MAX_FRAME_SIZE);
            assert_eq!(
                tx.enqueue_for_peer(1, &bulk, 10).unwrap(),
                EnqueueOutcome::Enqueued
            );
        }
        let hb = make_heartbeat_frame(ROOM_ID, 1, 100, 1);
        assert_eq!(
            tx.enqueue_for_peer(1, &hb, 10).unwrap(),
            EnqueueOutcome::Enqueued
        );
        let emergency = make_emergency_frame(ROOM_ID, 2, 1);
        assert_eq!(
            tx.enqueue_for_peer(1, &emergency, 10).unwrap(),
            EnqueueOutcome::Enqueued
        );

        let mut received = Vec::new();
        for tick in 0..2000u64 {
            let sent = tx.flush_round(&backend, 10 + tick, 1);
            for rec in backend.drain_delivered() {
                assert!(
                    rec.bytes.len() <= mtu,
                    "chunk {} > mtu {} at tick {}",
                    rec.bytes.len(),
                    mtu,
                    tick
                );
                if let Some(frame) = rx.on_fragment(1, &rec.bytes, 10 + tick, None) {
                    received.push(frame);
                }
            }
            if sent == 0 {
                break;
            }
        }

        assert_eq!(received.len(), 8);
        assert_eq!(received[0], emergency, "mtu={mtu}: Emergency must arrive first");
        assert_eq!(received[1], hb, "mtu={mtu}: Critical must arrive before Bulk");
        assert!(
            received[2..]
                .iter()
                .all(|f| f.priority() == FramePriority::Bulk),
            "mtu={mtu}: remaining frames must be Bulk"
        );
    }
}

#[test]
fn slow_peer_backpressure_and_stall_never_delay_emergency_to_healthy_peers() {
    const ROOM_ID: u64 = 0x9002;
    let limits = RelayLimits {
        send_stall_timeout_ms: 1_500,
        ..RelayLimits::default()
    };
    let mut tx = MsrmV2Relay::new(limits.clone()).unwrap();
    let mut rx = MsrmV2Relay::new(limits).unwrap();
    let backend = FaultLoopbackBackend::new(0x9002);

    // 4 peers: peer 2 is permanently backpressured, peer 3 is transiently backpressured,
    // peers 1 & 4 are healthy (one at 185B MTU, one at 20B minimum MTU).
    let mtus = [(1u64, 185usize), (2, 185), (3, 185), (4, 20)];
    for (peer, mtu) in mtus {
        backend.set_peer_mtu(peer, mtu);
        tx.on_peer_connected(peer, mtu).unwrap();
        rx.on_peer_connected(peer, mtu).unwrap();
    }
    backend.set_peer_backpressured(2, true);
    backend.set_peer_backpressured(3, true);

    let bulk = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 400, 0x12);
    let emergency = make_emergency_frame(ROOM_ID, 5, 11);
    tx.broadcast(&bulk, 1000).unwrap();
    tx.broadcast(&emergency, 1000).unwrap();

    // First flush round: healthy peers 1 & 4 immediately get Emergency; peers 2 & 3 pause.
    tx.flush_round(&backend, 1005, 8);
    let mut delivered_emergency = Vec::new();
    for rec in backend.drain_delivered() {
        if let Some(MsrmV2Frame::Emergency(inc)) =
            rx.on_fragment(rec.peer_id, &rec.bytes, 1005, None)
        {
            assert_eq!(inc.incident_sequence, 11);
            delivered_emergency.push(rec.peer_id);
        }
    }
    assert_eq!(delivered_emergency, vec![1, 4]);
    assert_eq!(tx.peer_stats(2).unwrap().backpressure_events, 1);
    assert_eq!(tx.peer_stats(3).unwrap().backpressure_events, 1);

    // Release backpressure on peer 3 at t=1500ms -> peers 3 & 4 drain cleanly while peer 2 stays stalled.
    backend.set_peer_backpressured(3, false);
    tx.on_ready_to_write(3);
    tx.flush_round(&backend, 1500, 64);
    for rec in backend.drain_delivered() {
        if let Some(MsrmV2Frame::Emergency(_)) =
            rx.on_fragment(rec.peer_id, &rec.bytes, 1500, None)
        {
            delivered_emergency.push(rec.peer_id);
        }
    }
    assert_eq!(delivered_emergency, vec![1, 4, 3]);

    // Advance past send_stall_timeout_ms (1000 + 1500 = 2500ms): only stalled peer 2 is dropped!
    tx.step(Some(&backend), 2500);
    assert!(!tx.is_peer_connected(2));
    assert_eq!(tx.peer_queued_bytes(2), 0);
    assert_eq!(tx.peer_stats(2).unwrap().stall_drops, 1);
    assert!(backend.closed_peers().contains(&2));
    assert!(tx.is_peer_connected(1));
    assert!(tx.is_peer_connected(3));
    assert!(tx.is_peer_connected(4));
}

#[test]
fn deterministic_fault_injection_covers_drop_reorder_duplicate_timeout_and_seeded_loss() {
    const ROOM_ID: u64 = 0x9003;

    // 1. Mid-frame drop -> UnexpectedFragmentOrder, fail-closed + 0 buffered bytes.
    {
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(1);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        backend.add_fault_rule(FaultRule::DropNthFragment { peer_id: 1, nth: 2 });
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        rx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        tx.enqueue_for_peer(1, &make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 64, 0x55), 10)
            .unwrap();
        tx.flush_round(&backend, 10, 64);
        for rec in backend.drain_delivered() {
            assert!(rx.on_fragment(1, &rec.bytes, 10, Some(&backend)).is_none());
        }
        assert!(!rx.is_peer_connected(1));
        assert_eq!(rx.peer_reassembly_buffered_bytes(1), 0);
        assert!(rx.drain_events().iter().any(|e| matches!(
            e,
            RelayEvent::PeerDropped {
                reason: PeerDropReason::SarError(BtSarError::UnexpectedFragmentOrder {
                    expected: 1,
                    actual: 2
                }),
                ..
            }
        )));
    }

    // 2. Tail-chunk drop -> half-frame stays mid-reassembly until reassembly_timeout_ms, then fails closed.
    {
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(2);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        // 50B Emergency frame at 20B MTU = 4 chunks; drop chunk 4 (END).
        backend.add_fault_rule(FaultRule::DropNthFragment { peer_id: 1, nth: 4 });
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        rx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        tx.enqueue_for_peer(1, &make_emergency_frame(ROOM_ID, 2, 1), 1000)
            .unwrap();
        tx.flush_round(&backend, 1000, 16);
        for rec in backend.drain_delivered() {
            assert!(rx.on_fragment(1, &rec.bytes, 1000, None).is_none());
        }
        assert!(rx.peer_is_mid_reassembly(1));
        rx.step(Some(&backend), 5999);
        assert!(rx.is_peer_connected(1));
        rx.step(Some(&backend), 6000);
        assert!(!rx.is_peer_connected(1));
        assert_eq!(rx.peer_reassembly_buffered_bytes(1), 0);
        assert!(rx.drain_events().iter().any(|e| matches!(
            e,
            RelayEvent::PeerDropped {
                reason: PeerDropReason::SarError(BtSarError::ReassemblyTimedOut),
                ..
            }
        )));
    }

    // 3. Reordered pair -> fail-closed immediately.
    {
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(3);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        backend.add_fault_rule(FaultRule::ReorderPairAt {
            peer_id: 1,
            first_nth: 2,
        });
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        rx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        tx.enqueue_for_peer(1, &make_emergency_frame(ROOM_ID, 2, 2), 10)
            .unwrap();
        tx.flush_round(&backend, 10, 16);
        for rec in backend.drain_delivered() {
            assert!(rx.on_fragment(1, &rec.bytes, 10, None).is_none());
        }
        assert!(!rx.is_peer_connected(1));
        assert_eq!(backend.fault_counters().1, 1);
    }

    // 4. Duplicate chunk -> fail-closed immediately.
    {
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(4);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        backend.add_fault_rule(FaultRule::DuplicateNthFragment { peer_id: 1, nth: 1 });
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        rx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        tx.enqueue_for_peer(1, &make_emergency_frame(ROOM_ID, 2, 3), 10)
            .unwrap();
        tx.flush_round(&backend, 10, 16);
        for rec in backend.drain_delivered() {
            assert!(rx.on_fragment(1, &rec.bytes, 10, None).is_none());
        }
        assert!(!rx.is_peer_connected(1));
        assert_eq!(backend.fault_counters().2, 1);
    }

    // 5. Seeded pseudo-random loss is 100% reproducible for the same seed.
    let run_seeded = |seed: u64| -> (u64, Vec<usize>) {
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(seed);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        backend.add_fault_rule(FaultRule::SeededDropRate {
            peer_id: 1,
            per_mille: 300,
        });
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        tx.enqueue_for_peer(1, &make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 400, 0x99), 10)
            .unwrap();
        tx.flush_round(&backend, 10, 100);
        let delivered_lens: Vec<usize> = backend
            .drain_delivered()
            .into_iter()
            .map(|r| r.bytes.len())
            .collect();
        (backend.fault_counters().0, delivered_lens)
    };
    let a = run_seeded(0xCAFE_BABE);
    let b = run_seeded(0xCAFE_BABE);
    assert_eq!(a, b);
    assert!(a.0 > 0, "seeded 30% drop rate must drop at least one chunk");
}

#[test]
fn disconnect_reconnect_generation_guard_and_adapter_power_off_purge_stale_state() {
    const ROOM_ID: u64 = 0x9004;
    let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let backend = FaultLoopbackBackend::new(0x9004);
    backend.set_peer_mtu(7, BT_SAR_BOUNDED_BLE_MTU);
    tx.on_peer_connected(7, BT_SAR_BOUNDED_BLE_MTU).unwrap();
    let gen1 = rx.on_peer_connected(7, BT_SAR_BOUNDED_BLE_MTU).unwrap();

    // Send 2 of 6 chunks of a 954B diagnostic frame so rx holds a partial frame.
    let big = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 954, 0xCC);
    tx.enqueue_for_peer(7, &big, 100).unwrap();
    tx.flush_round(&backend, 100, 2);
    for rec in backend.drain_delivered() {
        assert!(rx
            .on_fragment_for_generation(7, gen1, &rec.bytes, 100, None)
            .is_none());
    }
    assert!(rx.peer_is_mid_reassembly(7));
    assert!(rx.peer_reassembly_buffered_bytes(7) > 0);

    // Grab the 3rd chunk from generation 1 before disconnecting to simulate a late stale delivery.
    tx.flush_round(&backend, 110, 1);
    let stale_chunk = backend.pop_delivered().unwrap().bytes;

    // Disconnect & reconnect: generation bumps, stale buffer is 0.
    tx.on_peer_disconnected(7);
    rx.on_peer_disconnected(7);
    assert_eq!(rx.peer_reassembly_buffered_bytes(7), 0);
    assert_eq!(tx.peer_queued_bytes(7), 0);

    tx.on_peer_connected(7, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
    let gen2 = rx.on_peer_connected(7, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
    assert!(gen2 > gen1);

    // Late generation-1 chunk must be ignored by generation guard and never poison gen2!
    assert!(rx
        .on_fragment_for_generation(7, gen1, &stale_chunk, 200, None)
        .is_none());
    assert!(rx.is_peer_connected(7));
    assert_eq!(rx.peer_reassembly_buffered_bytes(7), 0);

    // High ordinary message_id arrives cleanly in gen2, followed by Emergency(seq=1)
    // which must NOT be suppressed by the high ordinary message_id!
    backend.set_peer_mtu(7, BT_SAR_MIN_PAYLOAD_MTU);
    let high_ord = make_heartbeat_frame(ROOM_ID, 1, 999_999, 50);
    let emergency = make_emergency_frame(ROOM_ID, 3, 1);
    tx.enqueue_for_peer(7, &high_ord, 300).unwrap();
    tx.flush_round(&backend, 300, 64);
    let mut got_ord = false;
    for rec in backend.drain_delivered() {
        if let Some(frame) = rx.on_fragment_for_generation(7, gen2, &rec.bytes, 300, None) {
            assert_eq!(frame, high_ord);
            got_ord = true;
        }
    }
    assert!(got_ord);

    tx.enqueue_for_peer(7, &emergency, 310).unwrap();
    tx.flush_round(&backend, 310, 64);
    let mut got_em = false;
    for rec in backend.drain_delivered() {
        if let Some(frame) = rx.on_fragment_for_generation(7, gen2, &rec.bytes, 310, None) {
            assert_eq!(frame, emergency);
            got_em = true;
        }
    }
    assert!(got_em);

    // Adapter power-off must immediately drop all active peers fail-closed and purge buffers.
    tx.enqueue_for_peer(7, &big, 400).unwrap();
    assert!(tx.peer_queued_bytes(7) > 0);
    tx.on_adapter_state_changed(BleAdapterState::PoweredOff, Some(&backend));
    assert!(tx.active_peer_ids().is_empty());
    assert_eq!(tx.peer_queued_bytes(7), 0);
}

#[test]
fn relay_enforces_max_peers_and_validates_state_frames_and_room_meta_v2() {
    let limits = RelayLimits {
        max_peers: 2,
        ..RelayLimits::default()
    };
    let mut relay = MsrmV2Relay::new(limits).unwrap();
    relay.on_peer_connected(1, 185).unwrap();
    relay.on_peer_connected(2, 185).unwrap();
    assert_eq!(
        relay.on_peer_connected(3, 185),
        Err(RelayError::MaxPeersReached)
    );

    // Validate RoomMetaV2 across both BLE topologies.
    for topo in [BleTopology::HostPeripheral, BleTopology::HostCentral] {
        let meta = RoomMetaV2 {
            topology: topo,
            display_name: "Relay Host".to_owned(),
            capabilities: MsrmV2Capabilities::ALL,
        };
        let encoded = meta.encode().unwrap();
        assert_eq!(RoomMetaV2::decode(&encoded).unwrap(), meta);
    }

    // Validate state-bearing Countdown frame round-trips through BT-SAR + relay.
    let state = MsrmV2State {
        revision: 12,
        fingerprint: 0,
        match_id: Some(3),
        assignments: vec![
            MsrmV2StationAssignment {
                member_id: 1,
                station: Some(MsrmV2AllianceStation::Red1),
            },
            MsrmV2StationAssignment {
                member_id: 2,
                station: Some(MsrmV2AllianceStation::Blue2),
            },
        ],
        ready_members: vec![],
        participants: vec![1, 2],
        phase: Some(MsrmV2Phase::Countdown),
    }
    .sealed()
    .unwrap();
    let frame = MsrmV2Frame::Ordinary(MsrmV2Message {
        direction: MsrmV2Direction::HostToMember,
        key: MsrmV2MessageKey {
            room_id: 0xAA01,
            sender_id: 1,
            membership_id: MsrmV2MembershipId::from_test_index(1),
            attachment_id: 1,
            message_id: 12,
        },
        kind: MsrmV2MessageKind::Countdown,
        revision: state.revision,
        state_fingerprint: state.fingerprint,
        body: MsrmV2Body::State(state),
    });
    let wire = encode_msrm_v2(&frame).unwrap();
    assert_eq!(decode_msrm_v2(&wire).unwrap(), frame);
    let mut frag = BtSarFragmenter::new(0);
    let chunks = frag.fragment(&wire, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
    let mut got = None;
    for chunk in &chunks {
        if let Some(f) = relay.on_fragment(1, chunk, 50, None) {
            got = Some(f);
        }
    }
    assert_eq!(got, Some(frame));

    // Self-test battery remains 100% green at both 185B and 20B.
    assert!(run_msrm_v2_relay_self_test(12345, BT_SAR_BOUNDED_BLE_MTU).all_passed());
    assert!(run_msrm_v2_relay_self_test(12345, BT_SAR_MIN_PAYLOAD_MTU).all_passed());
}
