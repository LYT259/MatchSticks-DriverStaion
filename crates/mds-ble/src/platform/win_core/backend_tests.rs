//! #549：Peripheral 写入路径的离线行为测试。真实实现 + 可控 WinRT 替身，三平台都跑。
//! 每个 `FakeTarget` 对应一个已订阅的 Peripheral 客户端；`id` 只是测试给替身起的编号。

use super::backend::Role;
use super::fake::{disconnected, frag, peripheral, rig, subscriptions, wait_until, STUCK};
use super::send::{SendFailure, SendOutcome};
use super::{Timings, MAX_POOL_QUEUE, MAX_SEND_WORKERS, SWIFT_SEND_STALL_TIMEOUT};
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// #549.1 / #549.2 非阻塞与三种返回值的语义
// ---------------------------------------------------------------------------

#[test]
fn write_returns_immediately_even_while_the_platform_send_is_stuck() {
    let rig = peripheral(STUCK);
    assert!(rig.core.is_peripheral());
    assert_eq!(rig.core.client_mtu(9999), None, "no client, no MTU");
    let peers = rig.subscribe(&[("device-A", 100)]);
    let a = peers["device-A"];
    assert_eq!(rig.core.client_mtu(a), Some(244), "MTU is remembered per subscribed client");
    rig.fake.hold(100);
    let caller = std::thread::current().id();

    let t0 = Instant::now();
    let first = rig.write(a, &frag(0x01, 7, 0, 3, 0xAA, 240));
    let first_took = t0.elapsed();
    let second = rig.write(a, &frag(0x00, 7, 1, 3, 0xBB, 240));
    let second_took = t0.elapsed();

    assert_eq!(first, BleWriteResult::Accepted);
    // 在途期间第二片是 Backpressured，不是 Unavailable：这是拥塞，不是断链。
    assert_eq!(second, BleWriteResult::Backpressured);
    // 平台写还扣着（离 5 秒超时还远），两次调用却早已返回：调用线程没有等平台写。
    assert!(first_took < Duration::from_secs(2), "write_fragment blocked for {first_took:?}");
    assert!(second_took < Duration::from_secs(2), "write_fragment blocked for {second_took:?}");
    assert!(
        wait_until(Duration::from_secs(20), || rig.fake.active_for(100) == 1),
        "the accepted fragment must be in flight on a worker"
    );
    assert!(!rig.fake.ran_on(caller), "the platform send must not run on the calling thread");
    // 被反压的那一片后端没有留存：平台上只发起了第一片。
    assert_eq!(rig.fake.started_for(100), vec![frag(0x01, 7, 0, 3, 0xAA, 240)]);
    rig.quiet("the send is stuck and nothing has completed");

    // 平台写完成 → 只给这个对端发 ReadyToWrite，调用方据此重发第二片。
    rig.fake.release(100, SendOutcome::Delivered);
    rig.ready(a);
}

#[test]
fn unknown_empty_or_shut_down_writes_are_unavailable_and_never_reach_the_platform() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100)]);
    let a = peers["device-A"];
    assert_eq!(rig.write(9999, &[1]), BleWriteResult::Unavailable);
    assert_eq!(rig.write(a, &[]), BleWriteResult::Unavailable);
    assert_eq!(rig.fake.total_started(), 0);
    assert!(rig.drain().is_empty(), "rejected writes emit no events");

    rig.core.shutdown();
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Unavailable);
    assert_eq!(rig.fake.total_started(), 0);
    assert!(rig.drain().is_empty(), "shutdown emits nothing");
}

#[test]
fn central_role_rejects_peripheral_writes() {
    let rig = rig(
        Role::Central,
        Timings {
            send_timeout: STUCK,
            ..Timings::for_tests()
        },
    );
    assert!(!rig.core.is_peripheral());
    assert_eq!(rig.write(10, &[1]), BleWriteResult::Unavailable);
    assert_eq!(rig.fake.total_started(), 0);
}

// ---------------------------------------------------------------------------
// #549.3 ReadyToWrite 只发给恢复的那个对端
// ---------------------------------------------------------------------------

#[test]
fn ready_to_write_goes_only_to_the_peer_whose_send_completed() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100), ("device-B", 200)]);
    let (a, b) = (peers["device-A"], peers["device-B"]);
    rig.fake.hold(100);
    rig.fake.hold(200);
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    assert_eq!(rig.write(b, &[2]), BleWriteResult::Accepted);
    // 两个对端的写同时在途：彼此不排队。
    assert!(wait_until(Duration::from_secs(20), || {
        rig.fake.active_for(100) == 1 && rig.fake.active_for(200) == 1
    }));

    rig.fake.release(200, SendOutcome::Delivered);
    rig.ready(b);
    // A 还扣着：不能因为 B 恢复就给 A 发 ReadyToWrite。
    rig.quiet("device-A is still stuck");
    assert!(rig.fake.is_held(100));

    rig.fake.release(100, SendOutcome::Delivered);
    rig.ready(a);
    assert!(rig.drain().is_empty());
}

// ---------------------------------------------------------------------------
// #549.5 多片按序、不丢、不重
// ---------------------------------------------------------------------------

#[test]
fn multi_fragment_frame_is_delivered_once_in_order_across_backpressure() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100)]);
    let a = peers["device-A"];
    // 一个 3 片的 BT-SAR 帧（START 片在途时后两片会被反压）。
    let frame = [
        frag(0x01, 9, 0, 3, 0x10, 240),
        frag(0x00, 9, 1, 3, 0x11, 240),
        frag(0x02, 9, 2, 3, 0x12, 67),
    ];

    // 第 1 片被扣住：Accepted，但完成之前没有 ReadyToWrite。
    rig.fake.hold(100);
    assert_eq!(rig.write(a, &frame[0]), BleWriteResult::Accepted);
    rig.quiet("first fragment still in flight");
    // Swift 出站队列这时候重发同一片：必须拿到 Backpressured，并且这一片不能被平台发第二次。
    assert_eq!(rig.write(a, &frame[0]), BleWriteResult::Backpressured);
    assert_eq!(rig.write(a, &frame[1]), BleWriteResult::Backpressured);
    rig.fake.release(100, SendOutcome::Delivered);
    rig.ready(a);

    // 后两片不再扣住：Accepted 之后各自一条 ReadyToWrite。
    for bytes in &frame[1..] {
        assert_eq!(rig.write(a, bytes), BleWriteResult::Accepted);
        rig.ready(a);
    }

    assert_eq!(rig.fake.started_for(100), frame.iter().map(|f| f.clone()).collect::<Vec<_>>());
    assert!(rig.drain().is_empty(), "no disconnects, no extra readiness events");
}

// ---------------------------------------------------------------------------
// #549.4 区分暂时拥塞 / 超时 / 退订 / 真实断链
// ---------------------------------------------------------------------------

#[test]
fn transient_congestion_is_backpressure_not_a_disconnect() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100)]);
    let a = peers["device-A"];
    rig.fake.hold(100);
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Backpressured);
    // 扣住的这段时间里什么事件都不该有：拥塞不是断链，超时（5 秒）也远没到。
    rig.quiet("congested but not timed out");
    rig.fake.release(100, SendOutcome::Delivered);
    rig.ready(a);
    // 恢复后被反压的那一片原样重发，正好发一次。
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Accepted);
    rig.ready(a);
    assert_eq!(rig.fake.started_for(100), vec![vec![1], vec![2]]);
    assert!(rig.drain().is_empty());
}

#[test]
fn send_timeout_drops_only_the_stalled_peer_and_says_it_timed_out() {
    let timeout = Duration::from_millis(300);
    let rig = peripheral(timeout);
    let peers = rig.subscribe(&[("device-A", 100), ("device-B", 200)]);
    let (a, b) = (peers["device-A"], peers["device-B"]);
    rig.fake.hold(100);
    let t0 = Instant::now();
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    assert_eq!(rig.write(b, &[2]), BleWriteResult::Accepted);

    // 健康的 B 照常完成；扣住的 A 在超时后被显式断链，原因写明是超时。
    rig.ready(b);
    let reason = rig.disconnect_reason(a);
    assert!(reason.contains("timed out"), "reason: {reason}");
    assert!(t0.elapsed() >= timeout, "A must be dropped at the timeout, not before");
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Unavailable, "a dropped link never accepts writes");
    rig.quiet("A is gone; no late ReadyToWrite for A");

    // B 没有被 A 的超时连累。
    assert_eq!(rig.write(b, &[3]), BleWriteResult::Accepted);
    rig.ready(b);
    assert!(!rig.drain().iter().any(|ev| disconnected(ev, b)), "healthy peer B must stay up");
}

#[test]
fn unsubscribed_peer_is_disconnected_and_its_late_send_completion_is_ignored() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100), ("device-B", 200)]);
    let (a, b) = (peers["device-A"], peers["device-B"]);
    rig.fake.hold(100);
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    // A 在通知还在途时退订：平台报的在场列表里只剩 B。
    rig.core
        .on_subscriptions_changed(subscriptions(&[("device-B", 200)]));
    let reason = rig.disconnect_reason(a);
    assert!(reason.contains("removed client"), "reason: {reason}");
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Unavailable);

    // A 那片通知这时才完成：链路已经没了，不得再发 ReadyToWrite，也不得二次断链。
    rig.fake.release(100, SendOutcome::Delivered);
    rig.quiet("late completion of an unsubscribed peer");

    assert_eq!(rig.write(b, &[3]), BleWriteResult::Accepted);
    rig.ready(b);
    assert!(rig.drain().is_empty());
}

#[test]
fn notify_failures_become_explicit_disconnects_with_distinguishable_reasons() {
    let cases: [(SendFailure, &str); 4] = [
        (SendFailure::Disconnected, "disconnected"),
        (SendFailure::Unsubscribed, "unsubscribed"),
        (SendFailure::Rejected("ProtocolError"), "ProtocolError"),
        (
            SendFailure::StartFailed("stack said no".to_owned()),
            "stack said no",
        ),
    ];
    for (failure, needle) in cases {
        let rig = peripheral(STUCK);
        let peers = rig.subscribe(&[("device-A", 100)]);
        let a = peers["device-A"];
        rig.fake.plan(100, SendOutcome::Failed(failure.clone()));
        assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
        let reason = rig.disconnect_reason(a);
        assert!(reason.contains(needle), "{failure:?} → reason: {reason}");
        assert_eq!(rig.write(a, &[2]), BleWriteResult::Unavailable);
        // 被平台拒绝的那一片绝不重发：没有第二条平台写。
        assert_eq!(rig.fake.started_for(100).len(), 1);
        rig.quiet("a failed link is closed for good");
    }
}

// ---------------------------------------------------------------------------
// 本地关闭、重新连接、停机与射频状态
// ---------------------------------------------------------------------------

#[test]
fn local_close_makes_in_flight_completion_stale_and_a_real_resubscribe_reconnects() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100), ("device-B", 200)]);
    let a = peers["device-A"];
    rig.fake.hold(100);
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    // 房主在软件层撤销 A。
    rig.core.close_client(a);
    assert!(!rig.core.deliver_inbound("device-A", vec![9]), "revoked peer's inbound writes are refused");
    rig.fake.release(100, SendOutcome::Delivered);
    rig.quiet("a locally closed peer gets no late ReadyToWrite");
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Unavailable);
    // A 还挂在订阅列表里（只是被闩住）：平台再报一次在场也不能把它加回来。
    rig.core
        .on_subscriptions_changed(subscriptions(&[("device-A", 100), ("device-B", 200)]));
    rig.quiet("latched peer is not re-added while it never really unsubscribed");

    // A 真正退订再重新订阅：新连接、新代次，写恢复。
    rig.core
        .on_subscriptions_changed(subscriptions(&[("device-B", 200)]));
    rig.quiet("it was already revoked locally, so its unsubscribe is silent");
    rig.core
        .on_subscriptions_changed(subscriptions(&[("device-A", 100), ("device-B", 200)]));
    assert_eq!(rig.expect_connected(), a, "the device keeps its stable peer id");
    assert_eq!(rig.write(a, &[3]), BleWriteResult::Accepted);
    rig.ready(a);
    assert!(rig.core.deliver_inbound("device-A", vec![9]));
    match rig.next("FragmentReceived") {
        BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
            assert_eq!((peer_id, bytes), (a, vec![9]));
        }
        other => panic!("unexpected {other:?}"),
    }
}

#[test]
fn shutdown_reclaims_threads_and_ignores_every_late_callback() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100), ("device-B", 200)]);
    let b = peers["device-B"];
    rig.fake.hold(200);
    assert_eq!(rig.write(b, &[1]), BleWriteResult::Accepted);
    assert!(wait_until(Duration::from_secs(20), || rig.fake.active_for(200) == 1));

    rig.core.shutdown();
    assert!(rig.core.is_shut_down());
    assert_eq!(rig.write(b, &[2]), BleWriteResult::Unavailable);
    // 停机后平台送来的东西一律不收，也不再发事件。
    assert!(!rig.core.deliver_inbound("device-B", vec![9]));
    rig.core
        .on_subscriptions_changed(subscriptions(&[("device-C", 300)]));
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    rig.fake.release(200, SendOutcome::Delivered);
    rig.quiet("everything after shutdown is ignored");
    assert!(
        wait_until(Duration::from_secs(20), || rig.core.send_pool_stats().workers == 0),
        "send workers must exit after shutdown: {:?}",
        rig.core.send_pool_stats()
    );
    assert_eq!(rig.core.send_pool_stats().queued, 0);
    // 重复停机是幂等的。
    rig.core.shutdown();
    assert!(rig.drain().is_empty());
}

#[test]
fn adapter_state_changes_are_reported_once_and_close_every_send_gate() {
    let rig = peripheral(STUCK);
    let peers = rig.subscribe(&[("device-A", 100)]);
    let a = peers["device-A"];
    rig.fake.hold(100);
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);

    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    assert_eq!(rig.core.adapter_state(), BleAdapterState::PoweredOff);
    assert_eq!(rig.next("AdapterStateChanged(PoweredOff)"), BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff));
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    rig.quiet("an unchanged adapter state is not reported twice");
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Unavailable);
    // 射频关了：在途通知的完成作废。
    rig.fake.release(100, SendOutcome::Delivered);
    rig.quiet("completion of a write that straddled a radio-off transition");

    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    match rig.next("AdapterStateChanged(PoweredOn)") {
        BlePlatformEvent::AdapterStateChanged(st) => assert_eq!(st, BleAdapterState::PoweredOn),
        other => panic!("unexpected {other:?}"),
    }
    // 客户端仍然订阅着：门闩重开，写恢复。
    assert_eq!(rig.write(a, &[3]), BleWriteResult::Accepted);
    rig.ready(a);
    assert!(rig.drain().is_empty());
}

// ---------------------------------------------------------------------------
// #550.5 线程与队列上限（Peripheral 一侧）
// ---------------------------------------------------------------------------

#[test]
fn concurrent_sends_are_bounded_and_overflow_fails_loudly_instead_of_vanishing() {
    const PEERS: usize = MAX_SEND_WORKERS + MAX_POOL_QUEUE + 6;
    let rig = peripheral(STUCK);
    let clients: Vec<(String, u32)> = (0..PEERS)
        .map(|i| (format!("device-{i:03}"), 1000 + i as u32))
        .collect();
    let refs: Vec<(&str, u32)> = clients.iter().map(|(k, id)| (k.as_str(), *id)).collect();
    let peers = rig.subscribe(&refs);
    let ids: Vec<(String, u64, u32)> = clients
        .iter()
        .map(|(k, t)| (k.clone(), peers[k], *t))
        .collect();

    // 全部扣住：每个对端各提交一片，全都 Accepted（在途或在队列里）。
    for (_, _, target) in &ids {
        rig.fake.hold(*target);
    }
    for (_, peer, _) in &ids {
        assert_eq!(rig.write(*peer, &[1]), BleWriteResult::Accepted);
    }
    // 同时在跑的平台写不超过线程上限；线程池里排不下的片被显式断链，不会悄悄消失。
    assert!(rig.fake.total_active() <= MAX_SEND_WORKERS, "{} concurrent sends", rig.fake.total_active());
    let stats = rig.core.send_pool_stats();
    assert!(stats.peak_workers <= MAX_SEND_WORKERS, "{stats:?}");
    assert!(stats.queued <= MAX_POOL_QUEUE, "{stats:?}");
    // 写全都扣着，所以容量是死的：8 个在跑 + 64 个排队。被拒收的片数只随「队列灌满时
    // 工作线程已经取走了几片」在两条边界之间浮动；到这时已经不会再有新的提交。
    assert_eq!(stats.workers, MAX_SEND_WORKERS, "{stats:?}");
    assert!(stats.idle == 0, "{stats:?}");
    assert!(
        PEERS - MAX_POOL_QUEUE - MAX_SEND_WORKERS <= stats.rejected
            && stats.rejected <= PEERS - MAX_POOL_QUEUE,
        "{stats:?}"
    );
    let rejected = stats.rejected;

    // 放行全部：每个对端恰好得到一个结局——要么 ReadyToWrite，要么 DispatchFailed 断链。
    for (_, _, target) in &ids {
        rig.fake.release(*target, SendOutcome::Delivered);
    }
    let mut ready = std::collections::HashSet::new();
    let mut failed = std::collections::HashMap::new();
    for _ in 0..PEERS {
        match rig.next("final outcome") {
            BlePlatformEvent::ReadyToWrite { peer_id } => assert!(ready.insert(peer_id), "peer {peer_id} got ReadyToWrite twice"),
            BlePlatformEvent::PeerDisconnected { peer_id, reason } => {
                assert!(reason.contains("dispatch"), "reason: {reason}");
                assert!(failed.insert(peer_id, reason).is_none(), "peer {peer_id} dropped twice");
            }
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(failed.len(), rejected, "one explicit disconnect per rejected fragment");
    for (_, peer, target) in &ids {
        assert_ne!(ready.contains(peer), failed.contains_key(peer), "peer {peer} must have exactly one outcome");
        let sent = rig.fake.started_for(*target);
        if failed.contains_key(peer) {
            assert!(sent.is_empty(), "peer {peer}: a rejected fragment must never reach the platform");
        } else {
            assert_eq!(sent, vec![vec![1]], "peer {peer}: exactly its own fragment, once");
        }
    }
    assert!(
        wait_until(Duration::from_secs(20), || rig.core.send_pool_stats().workers == 0),
        "{:?}",
        rig.core.send_pool_stats()
    );
}

#[test]
fn default_send_timeout_stays_well_inside_the_swift_stall_budget() {
    let send = Timings::default().send_timeout;
    assert!(send < SWIFT_SEND_STALL_TIMEOUT, "send_timeout {send:?} must be below sendStallTimeout");
    assert!(
        SWIFT_SEND_STALL_TIMEOUT - send >= Duration::from_millis(300),
        "leave room for event delivery and the engine step"
    );
    assert_eq!(SWIFT_SEND_STALL_TIMEOUT, Duration::from_secs(2));
}
