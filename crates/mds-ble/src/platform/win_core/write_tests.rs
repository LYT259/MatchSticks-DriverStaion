//! #550：Central 多成员写入的隔离。方向 B 的房主同时挂 5 个成员，其中一个写得很慢。
//! 真实实现 + 可控 WinRT 替身，三平台都跑。

use super::backend::Role;
use super::fake::{disconnected, frag, peripheral, rig, wait_until, Rig, STUCK};
use super::send::{SendFailure, SendOutcome};
use super::{MAX_SEND_WORKERS, SWIFT_SEND_STALL_TIMEOUT, Timings};
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::time::{Duration, Instant};

/// 方向 B 满员：房主 + 5 个成员。地址簿按登记顺序发编号，第一个是 10。
const MEMBERS: [u64; 5] = [10, 11, 12, 13, 14];

fn central(send_timeout: Duration) -> Rig {
    let rig = rig(
        Role::Central,
        Timings {
            send_timeout,
            ..Timings::for_tests()
        },
    );
    assert!(!rig.core.is_peripheral());
    rig
}

/// 给每个成员摆好一条已打开的链路（走真实的 open_link 路径，替身直接放行）。
fn open_members(rig: &Rig) {
    for i in MEMBERS {
        let peer = rig.admit(i * 0x10);
        assert_eq!(peer, i, "address-book ids are handed out in order from 10");
        rig.open(peer);
    }
}

fn frame(seq: u8) -> Vec<Vec<u8>> {
    vec![
        frag(0x01, seq, 0, 3, 0x10 + seq, 240),
        frag(0x00, seq, 1, 3, 0x40 + seq, 240),
        frag(0x02, seq, 2, 3, 0x80 + seq, 67),
    ]
}

// ---------------------------------------------------------------------------
// #550.1 / #550.4 慢成员不拖累健康成员
// ---------------------------------------------------------------------------

#[test]
fn slow_member_write_does_not_delay_healthy_members() {
    let rig = central(STUCK);
    open_members(&rig);
    let (slow, healthy) = (MEMBERS[0], &MEMBERS[1..]);
    let slow_link = rig.fake.link_of(slow).unwrap();
    // 成员 A 的写卡住（射频重传、对端收得慢……），远不到 1.5 秒的写超时。
    rig.fake.hold(slow_link.id);
    let t0 = Instant::now();
    for peer in MEMBERS {
        assert_eq!(rig.write(peer, &[0xAA]), BleWriteResult::Accepted);
    }
    rig.wait_active(slow_link.id, 1);

    // 健康的 4 个成员立刻各自拿到自己的 ReadyToWrite，不用排在 A 后面。
    assert_eq!(rig.ready_set(healthy.len()), healthy.iter().copied().collect());
    assert!(
        t0.elapsed() < SWIFT_SEND_STALL_TIMEOUT,
        "healthy members waited {:?} behind the slow one",
        t0.elapsed()
    );
    rig.quiet("the slow member is still stuck");
    assert!(rig.fake.is_held(slow_link.id));

    // 健康成员各自跑完一个 3 片的帧，A 全程扣着也不受影响。
    for (i, peer) in healthy.iter().enumerate() {
        let link = rig.fake.link_of(*peer).unwrap();
        for bytes in frame(i as u8) {
            assert_eq!(rig.write(*peer, &bytes), BleWriteResult::Accepted);
            rig.ready(*peer);
        }
        assert_eq!(
            rig.fake.started_for(link.id).len(),
            4,
            "peer {peer} sent exactly its own fragments"
        );
    }
    assert!(
        t0.elapsed() < SWIFT_SEND_STALL_TIMEOUT,
        "healthy members took {:?} while the slow one was stuck",
        t0.elapsed()
    );
    assert_eq!(rig.fake.started_for(slow_link.id), vec![vec![0xAA]]);

    // A 的写终于完成：只有 A 收到 ReadyToWrite；全程没有任何成员被断链。
    rig.fake.release(slow_link.id, SendOutcome::Delivered);
    rig.ready(slow);
    assert!(rig.drain().is_empty(), "no member was dropped");
    assert!(rig.fake.released().is_empty());
    rig.settled();
}

#[test]
fn a_write_over_the_budget_drops_only_that_member_and_releases_only_its_handles() {
    let rig = central(Duration::from_millis(400));
    open_members(&rig);
    let (slow, healthy) = (MEMBERS[0], &MEMBERS[1..]);
    let slow_link = rig.fake.link_of(slow).unwrap();
    let slow_gen = rig.core.open_gen(slow).unwrap();
    rig.fake.hold(slow_link.id);
    for peer in MEMBERS {
        assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    }
    rig.wait_active(slow_link.id, 1);
    assert_eq!(rig.ready_set(healthy.len()), healthy.iter().copied().collect());

    // 超预算的是 A：只有它被显式断链，原因写明是超时；适配层被叫去释放的也只有 A 这一代句柄。
    let reason = rig.disconnect_reason(slow);
    assert!(reason.contains("timed out"), "reason: {reason}");
    rig.expect_released(&[(slow, slow_gen)], "only the stalled member's handles come back");
    assert_eq!(rig.write(slow, &[2]), BleWriteResult::Unavailable);
    rig.quiet("the dropped member produces nothing further");

    // 健康成员照常。
    for peer in healthy {
        assert_eq!(rig.write(*peer, &[2]), BleWriteResult::Accepted);
        rig.ready(*peer);
    }
    assert!(!rig.drain().iter().any(|ev| MEMBERS[1..].iter().any(|p| disconnected(ev, *p))));
    rig.expect_released(&[(slow, slow_gen)], "the healthy members' handles stay with the adapter");
    rig.settled();
}

// ---------------------------------------------------------------------------
// #550.2 同一成员内有序、单在途
// ---------------------------------------------------------------------------

#[test]
fn same_member_fragments_stay_ordered_with_only_one_in_flight() {
    let rig = central(STUCK);
    let peer = rig.admit(0x1000);
    let link = rig.open(peer);
    let fragments = frame(3);
    rig.fake.hold(link.id);
    assert_eq!(rig.write(peer, &fragments[0]), BleWriteResult::Accepted);
    rig.wait_active(link.id, 1);
    // 第一片在途：后面两片一律 Backpressured，且不会被平台发出去。
    assert_eq!(rig.write(peer, &fragments[1]), BleWriteResult::Backpressured);
    assert_eq!(rig.write(peer, &fragments[2]), BleWriteResult::Backpressured);
    assert_eq!(rig.fake.started_for(link.id), vec![fragments[0].clone()]);
    rig.fake.release(link.id, SendOutcome::Delivered);
    rig.ready(peer);
    for bytes in &fragments[1..] {
        assert_eq!(rig.write(peer, bytes), BleWriteResult::Accepted);
        rig.ready(peer);
    }
    assert_eq!(rig.fake.started_for(link.id), fragments);
    assert_eq!(rig.fake.peak_active(), 1, "one platform write at a time per member");
    assert!(rig.drain().is_empty());
    rig.settled();
}

// ---------------------------------------------------------------------------
// #550.5 并发与上限
// ---------------------------------------------------------------------------

#[test]
fn five_members_write_concurrently_and_threads_stay_bounded() {
    let rig = central(STUCK);
    open_members(&rig);
    let links: Vec<_> = MEMBERS.iter().map(|p| rig.fake.link_of(*p).unwrap()).collect();
    for link in &links {
        rig.fake.hold(link.id);
    }
    for peer in MEMBERS {
        assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    }
    // 5 个成员的写同时在途：每个成员各占一个线程池位，彼此不排队。
    assert!(
        wait_until(Duration::from_secs(20), || rig.fake.total_active() == MEMBERS.len()),
        "active = {}",
        rig.fake.total_active()
    );
    for link in &links {
        assert_eq!(rig.fake.active_for(link.id), 1);
    }
    let stats = rig.core.send_pool_stats();
    assert_eq!(stats.workers, MEMBERS.len(), "{stats:?}");
    assert!(stats.peak_workers <= MAX_SEND_WORKERS, "{stats:?}");

    for link in &links {
        rig.fake.release(link.id, SendOutcome::Delivered);
    }
    assert_eq!(rig.ready_set(MEMBERS.len()), MEMBERS.into_iter().collect());
    rig.settled();
}

// ---------------------------------------------------------------------------
// 代次：关掉 / 重开之后的迟到完成
// ---------------------------------------------------------------------------

#[test]
fn link_closed_during_in_flight_write_makes_its_completion_stale() {
    let rig = central(STUCK);
    let peer = rig.admit(0x1000);
    let link = rig.open(peer);
    let gen = rig.core.open_gen(peer).unwrap();
    rig.fake.hold(link.id);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.wait_active(link.id, 1);
    assert!(rig.core.tear_link(peer, None, "test close"));
    assert_eq!(rig.disconnect_reason(peer), "test close");
    rig.fake.release(link.id, SendOutcome::Delivered);
    rig.quiet("a closed link gets no late ReadyToWrite");
    assert_eq!(rig.write(peer, &[2]), BleWriteResult::Unavailable);
    rig.expect_released(&[(peer, gen)], "closing hands the handles back exactly once");
    rig.all_released();
}

#[test]
fn reopened_link_is_a_new_generation_and_old_callbacks_cannot_touch_it() {
    let rig = central(STUCK);
    let peer = rig.admit(0x1000);
    let old = rig.open(peer);
    let old_gen = rig.core.open_gen(peer).unwrap();
    rig.fake.hold(old.id);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    assert!(rig.core.tear_link(peer, None, "closed"));
    assert_eq!(rig.disconnect_reason(peer), "closed");
    // 断开后立刻重连：新一代、新句柄。
    let new = rig.open(peer);
    let new_gen = rig.core.open_gen(peer).unwrap();
    assert!(new_gen > old_gen);
    assert_ne!(new.id, old.id);
    assert_eq!(rig.core.link_mtu(peer), Some(244));

    // 旧连接的写这时才完成：不能给新连接发 ReadyToWrite。
    rig.fake.release(old.id, SendOutcome::Delivered);
    rig.quiet("old generation's late completion");
    // 旧连接的「断开」通知迟到：不能摘掉新连接。
    assert!(!rig.core.tear_link(peer, Some(old_gen), "late disconnect from the old link"));
    rig.expect_released(&[(peer, old_gen)], "a stale disconnect releases nothing");
    assert_eq!(rig.write(peer, &[2]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert_eq!(rig.fake.started_for(new.id), vec![vec![2]]);
    assert_eq!(rig.fake.started_for(old.id), vec![vec![1]]);
    assert!(rig.drain().is_empty());
    rig.settled();
}

// ---------------------------------------------------------------------------
// #550.3 写失败 → 显式断链，适配层恰好被通知一次
// ---------------------------------------------------------------------------

#[test]
fn write_failure_closes_the_link_once_and_tells_the_adapter_once() {
    let cases: [(SendFailure, &str); 3] = [
        (SendFailure::Disconnected, "disconnected"),
        (SendFailure::Rejected("Unreachable"), "Unreachable"),
        (SendFailure::StartFailed("op refused".to_owned()), "op refused"),
    ];
    for (failure, needle) in cases {
        let rig = central(STUCK);
        let peer = rig.admit(0x1000);
        let link = rig.open(peer);
        let gen = rig.core.open_gen(peer).unwrap();
        rig.fake.plan(link.id, SendOutcome::Failed(failure.clone()));
        assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
        let reason = rig.disconnect_reason(peer);
        assert!(reason.contains(needle), "{failure:?} → {reason}");
        rig.expect_released(&[(peer, gen)], "handles come back exactly once");
        assert_eq!(rig.write(peer, &[2]), BleWriteResult::Unavailable);
        assert_eq!(rig.fake.started_for(link.id).len(), 1, "a rejected fragment is never retried");
        rig.quiet("nothing after the link is gone");
        rig.expect_released(&[(peer, gen)], "nothing more comes back after the link is gone");
        // 已经摘掉的链路再收到「断开」通知：幂等，什么都不发生。
        assert!(!rig.core.tear_link(peer, Some(gen), "duplicate disconnect"));
        rig.quiet("a duplicate disconnect is ignored");
        rig.all_released();
    }
}

// ---------------------------------------------------------------------------
// 射频状态与角色边界
// ---------------------------------------------------------------------------

#[test]
fn radio_off_closes_central_links_and_they_need_a_fresh_open_afterwards() {
    let rig = central(STUCK);
    let peer = rig.admit(0x1000);
    let link = rig.open(peer);
    let old_gen = rig.core.open_gen(peer).unwrap();
    rig.fake.hold(link.id);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.wait_active(link.id, 1);
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOff)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff)
    );
    assert_eq!(rig.disconnect_reason(peer), "Bluetooth adapter is PoweredOff; link dropped");
    rig.expect_released(&[(peer, old_gen)], "radio off releases the link handles");
    rig.fake.release(link.id, SendOutcome::Delivered);
    rig.quiet("completion straddling a radio-off transition");
    assert_eq!(rig.write(peer, &[2]), BleWriteResult::Unavailable);

    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOn)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOn)
    );
    // 链路已经没了：要等上层重新 open_link（新一代）才能写。
    assert_eq!(rig.write(peer, &[3]), BleWriteResult::Unavailable);
    let fresh = rig.open(peer);
    assert!(rig.core.open_gen(peer).unwrap() > old_gen);
    assert_eq!(rig.write(peer, &[4]), BleWriteResult::Accepted);
    rig.ready(peer);
    assert_eq!(rig.fake.started_for(fresh.id), vec![vec![4]]);
    rig.settled();
}

#[test]
fn peripheral_role_ignores_central_link_bookkeeping() {
    let rig = peripheral(STUCK);
    assert!(!rig.core.open_link(10), "a Peripheral backend never opens Central links");
    assert_eq!(rig.core.open_gen(10), None);
    assert!(!rig.core.tear_link(10, None, "close"));
    assert_eq!(rig.core.link_mtu(10), None);
    assert_eq!(rig.write(10, &[1]), BleWriteResult::Unavailable);
    assert_eq!(rig.fake.total_started(), 0);
    assert_eq!(rig.fake.total_opens_started(), 0);
    assert!(rig.drain().is_empty());
    rig.settled();
}

#[test]
fn shutdown_releases_link_handles_and_ignores_late_completions() {
    let rig = central(STUCK);
    let peer = rig.admit(0x1000);
    let link = rig.open(peer);
    let gen = rig.core.open_gen(peer).unwrap();
    rig.fake.hold(link.id);
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Accepted);
    rig.wait_active(link.id, 1);
    rig.core.shutdown();
    rig.expect_released(&[(peer, gen)], "shutdown hands every handle back");
    rig.fake.release(link.id, SendOutcome::Failed(SendFailure::Disconnected));
    rig.quiet("nothing after shutdown");
    assert_eq!(rig.write(peer, &[2]), BleWriteResult::Unavailable);
    rig.expect_released(&[(peer, gen)], "no second release for a late completion");
    assert!(rig.drain().is_empty(), "shutdown emits nothing");
    rig.all_released();
}
