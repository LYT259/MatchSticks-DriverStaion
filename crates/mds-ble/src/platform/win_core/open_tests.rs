//! #551：Central 建链不阻塞调用线程、迟到回调按代次隔离、失败 / 取消 / 停扫 / 射频关闭之后
//! 不留句柄。真实实现 + 可控 WinRT 替身，三平台都跑。
//!
//! 每个用例收尾都调 [`Rig::settled`]（链路全都摘掉的用例调 [`Rig::all_released`]）：
//! 两个线程池的线程全部退出、适配层手里该还的句柄都还了、替身没发现「句柄带着别的代次
//! 还回来」或「还了两次」这类不一致。

use super::fake::{central_with, wait_until, OpenPlan, Rig, Stage, OTHER_SERVICE, STUCK, WAIT};
use super::{Timings, MAX_LINK_QUEUE, MAX_LINK_WORKERS};
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::time::{Duration, Instant};

const A: u64 = 0xA000;
const B: u64 = 0xB000;

fn fast() -> Timings {
    Timings {
        send_timeout: STUCK,
        ..Timings::for_tests()
    }
}

/// 建链期限很长的夹具：被扣住的建链要跨好几个断言。
fn central_held() -> Rig {
    central_with(Timings {
        open_timeout: WAIT,
        ..fast()
    })
}

/// 建链期限很短的夹具：专测「到期」。
fn central_with_open_timeout(open_timeout: Duration) -> Rig {
    central_with(Timings {
        open_timeout,
        ..fast()
    })
}

/// 等替身把某个对端的句柄交出去（建链走到了订阅这一步），返回这一代。
fn wait_held_at_subscribe(rig: &Rig, peer: u64) -> u64 {
    assert!(
        wait_until(WAIT, || rig.fake.live_handles().len() == 1),
        "the open never reached the subscribe step"
    );
    let (_, gen) = rig.fake.live_handles()[0];
    assert!(rig.fake.open_held_at(peer).is_some(), "the open must still be held");
    gen
}

/// 等某个对端的建链走到第一步。
fn wait_open_started(rig: &Rig, peer: u64) -> u64 {
    assert!(wait_until(WAIT, || !rig.fake.opens_for(peer).is_empty()));
    rig.fake.opens_for(peer)[0].0
}

// ---------------------------------------------------------------------------
// #551.1 open_link 非阻塞
// ---------------------------------------------------------------------------

#[test]
fn open_link_returns_at_once_and_peer_connected_arrives_when_the_platform_finishes() {
    let rig = central_held();
    let peer = rig.admit(A);
    let caller = std::thread::current().id();
    rig.fake.hold_open(peer, Stage::Subscribe);

    // 调用线程只登记「开始建链」就回来：这时平台步骤已经卡在订阅上。
    let t0 = Instant::now();
    let accepted = rig.core.open_link(peer);
    let took = t0.elapsed();
    assert!(accepted, "a known peer is accepted");
    assert!(took < Duration::from_secs(2), "open_link blocked for {took:?}");
    let gen = wait_held_at_subscribe(&rig, peer);
    assert!(!rig.fake.open_ran_on(caller), "link setup must not run on the calling thread");
    assert_eq!(rig.fake.opens_for(peer), vec![(gen, Stage::Resolve), (gen, Stage::Subscribe)]);

    // 没连上之前：没有 PeerConnected，也不能写。
    rig.quiet("the subscribe is still in progress");
    assert_eq!(rig.core.link_mtu(peer), None);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Unavailable);

    // 平台步骤完成 → 一条 PeerConnected，带着 MTU；之后才收片。
    rig.fake.release_open(peer, OpenPlan::Succeed);
    assert_eq!(rig.expect_link_up(peer), 244);
    assert_eq!(rig.core.link_mtu(peer), Some(244));
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert!(rig.core.deliver_link_inbound(peer, gen, vec![7, 7]));
    match rig.next("FragmentReceived") {
        BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
            assert_eq!((peer_id, bytes), (peer, vec![7, 7]));
        }
        other => panic!("unexpected {other:?}"),
    }
    assert!(rig.drain().is_empty(), "exactly one PeerConnected for one accepted open");
    rig.settled();
}

#[test]
fn open_link_is_idempotent_while_opening_and_while_open() {
    let rig = central_held();
    let peer = rig.admit(A);
    rig.fake.hold_open(peer, Stage::Resolve);
    // 上层在链路建成之前反复 open_link（例如每次收到广播）：只发起一次。
    for _ in 0..3 {
        assert!(rig.core.open_link(peer));
    }
    let gen = wait_open_started(&rig, peer);
    assert_eq!(rig.fake.open_attempts(peer), 1, "exactly one platform open");
    rig.quiet("nothing is connected yet");
    rig.fake.release_open(peer, OpenPlan::Succeed);
    rig.expect_link_up(peer);
    // 已连上：再 open_link 直接算成功，不动链路、不发事件。
    assert!(rig.core.open_link(peer));
    assert_eq!(rig.fake.open_attempts(peer), 1, "an open link is not reopened");
    assert_eq!(rig.fake.opens_for(peer), vec![(gen, Stage::Resolve), (gen, Stage::Subscribe)]);
    assert_eq!(rig.core.open_gen(peer), Some(gen));
    rig.quiet("an open link is left alone");
    rig.settled();
}

#[test]
fn an_unknown_peer_is_rejected_at_once_with_only_a_log() {
    let rig = central_held();
    assert!(!rig.core.open_link(9999));
    let events = rig.drain();
    assert_eq!(events.len(), 1, "{events:?}");
    assert!(matches!(&events[0], BlePlatformEvent::Log(m) if m.contains("open_link(9999) rejected")));
    assert_eq!(rig.fake.total_opens_started(), 0);
    rig.all_released();
}

// ---------------------------------------------------------------------------
// #551.2 失败：恰好一条 PeerDisconnected、不留句柄、可以重开
// ---------------------------------------------------------------------------

#[test]
fn a_failed_open_reports_exactly_one_disconnect_leaves_no_handles_and_the_peer_reopens() {
    // 解析阶段就失败（对端不在了、GATT 服务不对……）：适配层手上没有句柄。
    let rig = central_held();
    let peer = rig.admit(A);
    rig.fake.plan_open(peer, OpenPlan::Fail { at: Stage::Resolve, detail: "service UUID not found" });
    assert!(rig.core.open_link(peer));
    let reason = rig.disconnect_reason(peer);
    assert!(reason.contains("GATT resolve") && reason.contains("service UUID not found"), "{reason}");
    assert_eq!(rig.fake.opens_for(peer).len(), 1, "it stopped at the failing step");
    rig.quiet("a failed open produces exactly one event");
    assert!(rig.fake.live_handles().is_empty());
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Unavailable);

    // 订阅阶段失败：适配层已经拿着句柄，失败路径自己把它们放回去。
    let peer_b = rig.admit(B);
    rig.fake.plan_open(peer_b, OpenPlan::Fail { at: Stage::Subscribe, detail: "Unreachable" });
    assert!(rig.core.open_link(peer_b));
    let reason = rig.disconnect_reason(peer_b);
    assert!(reason.contains("CCCD subscribe") && reason.contains("Unreachable"), "{reason}");
    assert_eq!(rig.fake.opens_for(peer_b).len(), 2);
    let gen_b = rig.fake.opens_for(peer_b)[0].0;
    rig.expect_released(&[(peer_b, gen_b)], "partial handles go back on failure");
    rig.quiet("no second event for peer B");

    // 同一个对端重开是新的一次：地址簿条目还在，不需要重新扫描。
    rig.fake.plan_open(peer, OpenPlan::Succeed);
    let first_gen = rig.fake.opens_for(peer)[0].0;
    let link = rig.open(peer);
    let second_gen = rig.core.open_gen(peer).unwrap();
    assert!(second_gen > first_gen, "every open is a new generation");
    assert_eq!(rig.fake.opens_for(peer).len(), 3, "resolve + subscribe again");
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert_eq!(rig.fake.started_for(link.id), vec![vec![1]]);
    rig.settled();
}

#[test]
fn an_open_past_the_deadline_fails_loudly_and_a_late_platform_result_changes_nothing() {
    let rig = central_with_open_timeout(Duration::from_millis(300));
    let peer = rig.admit(A);
    rig.fake.hold_open(peer, Stage::Subscribe);
    assert!(rig.core.open_link(peer));
    let gen = wait_held_at_subscribe(&rig, peer);
    // 到期：按超时断链，上层不会一直占着一个「在建」名额。
    let reason = rig.disconnect_reason(peer);
    assert!(reason.contains("timed out"), "{reason}");
    rig.expect_released(&[(peer, gen)], "the timed-out subscribe released its handles");
    rig.quiet("nothing follows a timed-out open");

    // 平台步骤在到期之后才完成（替身这时才放行）：什么都不能发生。
    rig.fake.release_open(peer, OpenPlan::Succeed);
    rig.quiet("a late platform result after the deadline");
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Unavailable);

    // 期限过后重开照常。
    rig.open(peer);
    rig.settled();
}

// ---------------------------------------------------------------------------
// #551.3 取消：close_link 在建链途中
// ---------------------------------------------------------------------------

#[test]
fn close_link_during_the_subscribe_step_cancels_the_open_and_the_late_success_only_returns_handles() {
    let rig = central_held();
    let peer = rig.admit(A);
    rig.fake.hold_open(peer, Stage::Subscribe);
    assert!(rig.core.open_link(peer));
    let gen = wait_held_at_subscribe(&rig, peer);

    assert!(rig.core.tear_link(peer, None, "Closed by local close_link request"));
    assert_eq!(rig.disconnect_reason(peer), "Closed by local close_link request");

    // 平台步骤这时才成功：核心不认这条链路，只把句柄要回去；绝没有迟到的 PeerConnected。
    rig.fake.release_open(peer, OpenPlan::Succeed);
    rig.quiet("a cancelled open never connects");
    rig.expect_released(&[(peer, gen)], "a cancelled open's late success only returns its handles");
    assert!(rig.fake.live_handles().is_empty());
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Unavailable);

    // 重复的 close / 迟到的断开通知：幂等。
    assert!(!rig.core.tear_link(peer, None, "close again"));
    assert!(!rig.core.tear_link(peer, Some(gen), "late disconnect"));
    rig.quiet("duplicate cleanup is silent");

    // 重新 open_link 是新一代，正常连上。
    let link = rig.open(peer);
    assert!(rig.core.open_gen(peer).unwrap() > gen);
    rig.expect_released(&[(peer, gen)], "the new link keeps its handles");
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert_eq!(rig.fake.started_for(link.id), vec![vec![1]]);
    rig.settled();
}

#[test]
fn cancelling_during_the_resolve_step_stops_before_any_handle_is_taken() {
    let rig = central_held();
    let peer = rig.admit(A);
    rig.fake.hold_open(peer, Stage::Resolve);
    assert!(rig.core.open_link(peer));
    let gen = wait_open_started(&rig, peer);
    assert!(rig.core.tear_link(peer, None, "closed while resolving"));
    assert_eq!(rig.disconnect_reason(peer), "closed while resolving");
    // 解析步骤结束后适配层问了一句「还算数吗」，得知不算，就地收手：没有走到订阅。
    rig.fake.release_open(peer, OpenPlan::Succeed);
    rig.quiet("a cancelled open never connects");
    assert!(wait_until(WAIT, || rig.core.link_pool_stats().workers == 0), "{:?}", rig.core.link_pool_stats());
    assert_eq!(rig.fake.opens_for(peer), vec![(gen, Stage::Resolve)]);
    assert!(rig.fake.released().is_empty(), "nothing was ever handed out");
    rig.all_released();
}

// ---------------------------------------------------------------------------
// #551.4 迟到回调按代次隔离
// ---------------------------------------------------------------------------

#[test]
fn late_inbound_callbacks_from_a_closed_or_previous_generation_are_dropped() {
    let rig = central_held();
    let peer = rig.admit(A);
    rig.open(peer);
    let old_gen = rig.core.open_gen(peer).unwrap();
    assert!(rig.core.deliver_link_inbound(peer, old_gen, vec![1]));
    match rig.next("accepted inbound fragment from current generation") {
        BlePlatformEvent::FragmentReceived { peer_id, bytes } => {
            assert_eq!((peer_id, bytes), (peer, vec![1]), "accepted fragment is delivered once")
        }
        other => panic!("expected FragmentReceived, got {other:?}"),
    }
    assert!(!rig.core.deliver_link_inbound(peer, old_gen, Vec::new()), "empty payloads are refused");
    assert!(!rig.core.deliver_link_inbound(peer, old_gen + 1, vec![1]), "a wrong generation is refused");

    assert!(rig.core.tear_link(peer, None, "closed"));
    assert_eq!(rig.disconnect_reason(peer), "closed");
    assert!(!rig.core.deliver_link_inbound(peer, old_gen, vec![2]), "the old link's notifications are dead");

    // 重连是新一代：旧代次的通知仍然不算数，新代次的才算。
    rig.open(peer);
    let new_gen = rig.core.open_gen(peer).unwrap();
    assert!(new_gen > old_gen);
    assert!(!rig.core.deliver_link_inbound(peer, old_gen, vec![3]));
    rig.quiet("no fragment from the old generation");
    assert!(rig.core.deliver_link_inbound(peer, new_gen, vec![4]));
    match rig.drain().as_slice() {
        [BlePlatformEvent::FragmentReceived { peer_id, bytes }] => {
            assert_eq!((*peer_id, bytes.clone()), (peer, vec![4]));
        }
        other => panic!("unexpected {other:?}"),
    }
    rig.settled();
}

#[test]
fn a_remote_disconnect_with_a_stale_generation_cannot_touch_the_link() {
    let rig = central_held();
    let (a, b) = (rig.admit(A), rig.admit(B));
    rig.open(a);
    rig.open(b);
    let (gen_a, gen_b) = (rig.core.open_gen(a).unwrap(), rig.core.open_gen(b).unwrap());
    assert_ne!(gen_a, gen_b, "each open has its own generation");

    // 旧连接的断开通知迟到：对不上号，什么都不做。
    assert!(!rig.core.tear_link(a, Some(gen_a - 1), "late disconnect"));
    rig.quiet("a stale generation is ignored");
    assert_eq!(rig.write(a, &[1]), BleWriteResult::Accepted);
    rig.ready(a);

    // 现役的断开通知：只摘 A，句柄恰好还一次；B 不受影响。
    assert!(rig.core.tear_link(a, Some(gen_a), "WinRT ConnectionStatusChanged(Disconnected)"));
    assert_eq!(rig.disconnect_reason(a), "WinRT ConnectionStatusChanged(Disconnected)");
    rig.expect_released(&[(a, gen_a)], "only A's handles come back, exactly once");
    assert_eq!(rig.write(a, &[2]), BleWriteResult::Unavailable);
    assert!(!rig.core.tear_link(a, Some(gen_a), "duplicate disconnect"));
    rig.quiet("duplicate disconnect is silent");
    assert_eq!(rig.write(b, &[3]), BleWriteResult::Accepted);
    rig.ready(b);
    assert_eq!(rig.fake.live_handles(), vec![(b, gen_b)]);
    rig.settled();
}

// ---------------------------------------------------------------------------
// #551.5 停扫 / 换目标 / 射频关闭 / 停机
// ---------------------------------------------------------------------------

#[test]
fn stopping_the_scan_discards_a_late_discovery_result_but_the_peer_stays_openable() {
    let rig = central_held();
    let scan = rig.scan();
    rig.fake.hold_meta(A);
    rig.discover(scan, A);
    assert!(wait_until(WAIT, || rig.fake.meta_reads(A) == 1), "the meta read must have started");
    let peer = rig.core.peer_id_for_addr(A).expect("the address is on file as soon as it is claimed");

    // 成员选中房间后先 stop_scanning 再 open_link：停扫不让在读的结果再上报……
    rig.core.stop_scan();
    rig.fake.release_meta(A, Ok(()));
    rig.quiet("a discovery result that arrives after stop_scanning is dropped");

    // ……但地址簿留着：同一个对端不重新扫描也能建链。
    assert_eq!(rig.core.peer_id_for_addr(A), Some(peer));
    let link = rig.open(peer);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert_eq!(rig.fake.started_for(link.id), vec![vec![1]]);
    rig.settled();
}

#[test]
fn an_open_in_progress_survives_stop_scanning() {
    let rig = central_held();
    let scan = rig.scan();
    rig.discover(scan, A);
    let peer = rig.core.peer_id_for_addr(A).unwrap();
    rig.expect_discovered(peer);
    rig.fake.hold_open(peer, Stage::Resolve);
    assert!(rig.core.open_link(peer));
    wait_open_started(&rig, peer);
    // 停扫只管发现；已经受理的建链继续走完。
    rig.core.stop_scan();
    rig.quiet("stop_scanning does not cancel an accepted open");
    rig.fake.release_open(peer, OpenPlan::Succeed);
    rig.expect_link_up(peer);
    rig.settled();
}

#[test]
fn a_discovery_result_from_a_previous_scan_generation_is_ignored() {
    let rig = central_held();
    let first = rig.scan();
    rig.fake.hold_meta(A);
    rig.discover(first, A);
    assert!(wait_until(WAIT, || rig.fake.meta_reads(A) == 1));
    let peer_a = rig.core.peer_id_for_addr(A).unwrap();

    // 停扫再开扫：新代次。旧 watcher 的迟到回调带着旧代次，直接当没看见。
    let second = rig.scan();
    assert!(second > first);
    rig.discover(first, B);
    assert_eq!(rig.fake.meta_reads(B), 0, "an old watcher's callback must not start any work");
    rig.fake.release_meta(A, Ok(()));
    rig.quiet("the old scan's result is dropped");

    // 新代次里同一个地址重新上报一次，别的地址正常发现。
    rig.discover(second, A);
    rig.expect_discovered(peer_a);
    rig.discover(second, B);
    let peer_b = rig.core.peer_id_for_addr(B).unwrap();
    assert_eq!(rig.expect_discovered(peer_b), vec![B as u8; 8]);
    rig.quiet("each peer is reported once per scan");
    rig.settled();
}

#[test]
fn switching_the_scan_target_retires_the_old_rooms_peers_but_keeps_active_links() {
    let rig = central_held();
    let scan = rig.scan();
    rig.discover(scan, A);
    rig.discover(scan, B);
    let (a, b) = (rig.core.peer_id_for_addr(A).unwrap(), rig.core.peer_id_for_addr(B).unwrap());
    rig.expect_discovered(a);
    rig.expect_discovered(b);
    let link_b = rig.open(b);
    let gen_b = rig.core.open_gen(b).unwrap();

    // 换成别的房间：旧房间里只是「扫到过」的 A 被清掉；连着的 B 原样保留。
    let next = rig.core.start_scan(OTHER_SERVICE).unwrap();
    assert!(next > scan);
    assert!(!rig.core.open_link(a), "a retired peer is unknown again");
    assert!(matches!(rig.next("log"), BlePlatformEvent::Log(_)));
    assert_eq!(rig.core.peer_id_for_addr(A), None);
    assert_eq!(rig.core.open_gen(b), Some(gen_b), "the active link keeps its generation");
    assert_eq!(rig.write(b, &[1]), BleWriteResult::Accepted);
    rig.ready(b);
    assert_eq!(rig.fake.started_for(link_b.id), vec![vec![1]]);
    rig.quiet("the active link is left alone");
    rig.settled();
}

#[test]
fn radio_off_cancels_pending_opens_and_releases_open_handles_then_everything_reopens() {
    let rig = central_held();
    let (a, b) = (rig.admit(A), rig.admit(B));
    rig.fake.hold_open(a, Stage::Resolve);
    assert!(rig.core.open_link(a));
    wait_open_started(&rig, a);
    rig.open(b);
    let gen_b = rig.core.open_gen(b).unwrap();

    // 射频关闭：在建的 A 收到「建链被取消」，连着的 B 收到断链并交出句柄。
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOff)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff)
    );
    for _ in 0..2 {
        match rig.next("A or B disconnected") {
            BlePlatformEvent::PeerDisconnected { peer_id, reason } if peer_id == a => {
                assert!(reason.contains("open_link cancelled"), "{reason}");
            }
            BlePlatformEvent::PeerDisconnected { peer_id, reason } if peer_id == b => {
                assert!(reason.contains("link dropped"), "{reason}");
            }
            other => panic!("unexpected {other:?}"),
        }
    }
    rig.expect_released(&[(b, gen_b)], "only the open link's handles come back");
    // A 的平台步骤这时才结束：不算数，也不发事件。
    rig.fake.release_open(a, OpenPlan::Succeed);
    rig.quiet("a cancelled open stays cancelled");
    assert!(rig.fake.live_handles().is_empty());

    // 射频回来：两个对端都要重新 open_link 才能用，并且都能用。
    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOn)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOn)
    );
    assert_eq!(rig.write(b, &[1]), BleWriteResult::Unavailable);
    rig.open(a);
    rig.open(b);
    assert!(rig.core.open_gen(b).unwrap() > gen_b);
    rig.settled();
}

#[test]
fn shutdown_releases_every_handle_and_silences_pending_opens() {
    let rig = central_held();
    let (a, b) = (rig.admit(A), rig.admit(B));
    rig.fake.hold_open(a, Stage::Subscribe);
    assert!(rig.core.open_link(a));
    let gen_a = wait_held_at_subscribe(&rig, a);
    rig.open(b);
    let gen_b = rig.core.open_gen(b).unwrap();

    rig.core.shutdown();
    // 已打开的 B 同步交还句柄；停机不发任何事件。
    rig.expect_released(&[(b, gen_b)], "the open link's handles come back at shutdown");
    assert!(rig.drain().is_empty(), "shutdown emits nothing");

    // 在建的 A 之后才完成：核心不认，句柄交回去，仍然没有事件。
    rig.fake.release_open(a, OpenPlan::Succeed);
    rig.quiet("nothing after shutdown");
    // 归还顺序是确定的：B 在停机时同步归还，A 的迟到成功之后才在线程池线程上归还。
    rig.expect_released(&[(b, gen_b), (a, gen_a)], "every handle is back exactly once");
    assert!(!rig.core.open_link(a), "no opens after shutdown");
    assert!(rig.drain().is_empty());
    rig.all_released();
}

// ---------------------------------------------------------------------------
// 发现：去重、限速、有界；建链：线程池排满时明确失败
// ---------------------------------------------------------------------------

#[test]
fn discovery_is_deduplicated_rate_limited_and_logged_once_per_failure() {
    // 重试间隔要长过「收到日志再报一次广告」这段时间，负载高时也不会误判成「该重试了」。
    let rig = central_with(Timings { discovery_retry: Duration::from_millis(800), ..fast() });
    let scan = rig.scan();
    // 同一地址的广告连着来好几帧：只读一次。
    rig.fake.hold_meta(A);
    for _ in 0..5 {
        rig.discover(scan, A);
    }
    assert!(wait_until(WAIT, || rig.fake.meta_reads(A) == 1));
    assert_eq!(rig.fake.meta_reads(A), 1);
    rig.fake.release_meta(A, Ok(()));
    let peer = rig.core.peer_id_for_addr(A).unwrap();
    rig.expect_discovered(peer);
    // 本次扫描已经上报过：再来广告既不重读也不重报。
    for _ in 0..3 {
        rig.discover(scan, A);
    }
    rig.quiet("a peer already reported in this scan is left alone");
    assert_eq!(rig.fake.meta_reads(A), 1);

    // 读失败：记一条日志，重试间隔内不再读，过了间隔才重试。
    rig.fake.plan_meta(B, Err("Unreachable"));
    rig.discover(scan, B);
    let peer_b = rig.core.peer_id_for_addr(B).unwrap();
    match rig.next("log") {
        BlePlatformEvent::Log(m) => assert!(m.contains("discovery failed") && m.contains("Unreachable"), "{m}"),
        other => panic!("unexpected {other:?}"),
    }
    rig.discover(scan, B);
    assert_eq!(rig.fake.meta_reads(B), 1, "no retry inside the retry interval");
    rig.quiet("a failed read is logged exactly once");
    // 对端又能连上了：过了重试间隔后的下一帧广告才重读，读到就上报。
    rig.fake.plan_meta(B, Ok(()));
    assert!(
        wait_until(WAIT, || {
            rig.discover(scan, B);
            rig.fake.meta_reads(B) == 2
        }),
        "the next advertisement after the interval retries"
    );
    rig.expect_discovered(peer_b);
    rig.quiet("the retry succeeded and is reported once");
    rig.settled();
}

#[test]
fn discovery_jobs_are_bounded_by_the_link_pool() {
    const ADDRS: u64 = (MAX_LINK_WORKERS + MAX_LINK_QUEUE + 10) as u64;
    const CAPACITY: usize = MAX_LINK_WORKERS + MAX_LINK_QUEUE;
    let rig = central_held();
    let scan = rig.scan();
    for i in 0..ADDRS {
        rig.fake.hold_meta(0x1000 + i);
        rig.discover(scan, 0x1000 + i);
    }
    // 每次 discover 都是同步调用：循环返回时 50 次认领已经全部处理完，拒收数从此不再变。
    // 线程与排队都不超过上限；排不下的那几个地址这一次不读。
    assert!(wait_until(WAIT, || rig.core.link_pool_stats().workers == MAX_LINK_WORKERS), "{:?}", rig.core.link_pool_stats());
    let stats = rig.core.link_pool_stats();
    assert!(stats.peak_workers <= MAX_LINK_WORKERS, "{stats:?}");
    assert!(stats.queued <= MAX_LINK_QUEUE, "{stats:?}");
    assert!(
        ADDRS as usize - CAPACITY <= stats.rejected && stats.rejected <= ADDRS as usize - MAX_LINK_QUEUE,
        "{stats:?}"
    );
    let accepted = ADDRS as usize - stats.rejected;
    let reading: usize = (0..ADDRS).map(|i| rig.fake.meta_reads(0x1000 + i)).sum();
    assert!(reading <= MAX_LINK_WORKERS, "{reading} reads at once");
    for i in 0..ADDRS {
        rig.fake.release_meta(0x1000 + i, Ok(()));
    }
    // 读了的都上报；没排上的等重试间隔过了、下一帧广告来了再读、再上报。
    let mut reported = std::collections::HashSet::new();
    for _ in 0..accepted {
        match rig.next("PeerDiscovered") {
            BlePlatformEvent::PeerDiscovered { peer_id, .. } => assert!(reported.insert(peer_id)),
            other => panic!("unexpected {other:?}"),
        }
    }
    assert!(wait_until(WAIT, || {
        for i in 0..ADDRS {
            rig.discover(scan, 0x1000 + i);
        }
        (0..ADDRS).map(|i| rig.fake.meta_reads(0x1000 + i)).sum::<usize>() == ADDRS as usize
    }), "every address is eventually read");
    for _ in accepted..ADDRS as usize {
        match rig.next("PeerDiscovered") {
            BlePlatformEvent::PeerDiscovered { peer_id, .. } => assert!(reported.insert(peer_id), "reported twice"),
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(reported.len(), ADDRS as usize);
    rig.quiet("no stray events");
    rig.settled();
}

#[test]
fn opens_that_cannot_be_queued_fail_loudly_with_one_disconnect_each() {
    const PEERS: usize = MAX_LINK_WORKERS + MAX_LINK_QUEUE + 4;
    let rig = central_held();
    let peers: Vec<u64> = (0..PEERS).map(|i| rig.admit(0x2000 + i as u64)).collect();
    for peer in &peers {
        rig.fake.hold_open(*peer, Stage::Resolve);
    }
    let t0 = Instant::now();
    for peer in &peers {
        assert!(rig.core.open_link(*peer), "accepted, or failed loudly right away");
    }
    assert!(t0.elapsed() < Duration::from_secs(2), "submitting {PEERS} opens took {:?}", t0.elapsed());
    assert!(wait_until(WAIT, || rig.core.link_pool_stats().workers == MAX_LINK_WORKERS), "{:?}", rig.core.link_pool_stats());
    let stats = rig.core.link_pool_stats();
    assert!(stats.peak_workers <= MAX_LINK_WORKERS, "{stats:?}");
    assert!(stats.queued <= MAX_LINK_QUEUE, "{stats:?}");

    // 排不下的那几个立刻收到一条带原因的 PeerDisconnected——上层不会干等。
    let mut rejected = Vec::new();
    for ev in rig.drain() {
        match ev {
            BlePlatformEvent::PeerDisconnected { peer_id, reason } => {
                assert!(reason.contains("could not be dispatched"), "{reason}");
                rejected.push(peer_id);
            }
            other => panic!("unexpected {other:?}"),
        }
    }
    rejected.sort_unstable();
    assert_eq!(rejected.len(), stats.rejected, "{stats:?}");
    // 建链全都扣着，容量是死的：8 个在跑 + 32 个排队；被拒数只随「队列灌满时线程已取走几个」浮动。
    assert!(
        PEERS - MAX_LINK_QUEUE - MAX_LINK_WORKERS <= rejected.len() && rejected.len() <= PEERS - MAX_LINK_QUEUE,
        "{stats:?}"
    );
    let accepted = PEERS - rejected.len();
    let started = rig.fake.total_opens_started();
    assert!(started <= MAX_LINK_WORKERS * 2, "{started} steps started at once");

    // 放行：排上的全部连上，各一条 PeerConnected；被拒的什么都没有。
    for peer in &peers {
        rig.fake.release_open(*peer, OpenPlan::Succeed);
    }
    let mut connected = std::collections::HashSet::new();
    for _ in 0..accepted {
        match rig.next("PeerConnected") {
            BlePlatformEvent::PeerConnected { peer_id, mtu_payload } => {
                assert_eq!(mtu_payload, 244);
                assert!(connected.insert(peer_id));
                assert!(!rejected.contains(&peer_id), "a rejected open must never connect");
            }
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(connected.len() + rejected.len(), PEERS, "every open has exactly one outcome");
    assert!(rig.drain().is_empty());
    rig.settled();
}
