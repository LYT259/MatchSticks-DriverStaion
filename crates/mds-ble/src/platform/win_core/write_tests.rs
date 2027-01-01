//! #550：Central 多成员写入的隔离。方向 B 的房主同时挂 5 个成员，其中一个写得很慢。
//! 真实实现 + 可控 WinRT 替身，三平台都跑。

use super::backend::Role;
use super::fake::{
    disconnected, frag, peripheral, rig, rig_with_send_workers, wait_until, Rig, QUIET, STUCK,
    WAIT,
};
use super::send::{SendFailure, SendOutcome};
use super::{MAX_SEND_WORKERS, Timings};
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::collections::HashSet;
use std::sync::mpsc::RecvTimeoutError;
use std::time::Duration;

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

fn central_with_send_workers(send_timeout: Duration, max_send_workers: usize) -> Rig {
    let rig = rig_with_send_workers(
        Role::Central,
        Timings {
            send_timeout,
            ..Timings::for_tests()
        },
        max_send_workers,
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

#[derive(Debug, PartialEq, Eq)]
enum IsolationFailure {
    /// 健康成员在预算内没拿到 `ReadyToWrite`（典型表现：被慢成员队头阻塞）。
    HealthyBlocked {
        phase: &'static str,
        received: usize,
        expected: usize,
    },
    /// 健康成员尚未全部完成，通道先出现非预期事件（例如慢成员先超时断链，或提前收到写就绪）。
    UnexpectedEvent {
        phase: &'static str,
        event: BlePlatformEvent,
    },
    /// 健康成员收到重复或错位的 `ReadyToWrite`。
    UnexpectedReadyPeer {
        phase: &'static str,
        peer_id: u64,
    },
    /// 健康成员宣称完成时，慢成员已经不再处于「在途阻塞未完成」态（破坏因果先后）。
    SlowPeerExitedEarly {
        phase: &'static str,
        active: usize,
        completed: usize,
        held: bool,
    },
}

/// 校验「慢成员写全程扣留在途时，健康成员必须能独立完成首片与完整 3 片帧写入」。
///
/// 不依赖脆弱的 2s 墙钟阈值跨 `quiet()` 与多轮跨线程调度，而是用同步扣留门闩与因果状态
/// 直接证明：健康成员全部完成期间，慢成员始终满足 `active == 1 && completed == 0 && held`，
/// 且期间没有出现任何断链或早到的慢成员回调。
fn verify_healthy_progress_while_slow_held(
    rig: &Rig,
    slow: u64,
    healthy: &[u64],
    wait_budget: Duration,
) -> Result<(), IsolationFailure> {
    let slow_link = rig.fake.link_of(slow).unwrap();
    let healthy_set: HashSet<u64> = healthy.iter().copied().collect();
    let ensure_slow_still_in_flight = |phase: &'static str| -> Result<(), IsolationFailure> {
        let active = rig.fake.active_for(slow_link.id);
        let completed = rig.fake.completed_for(slow_link.id);
        let held = rig.fake.is_held(slow_link.id);
        if active == 1 && completed == 0 && held {
            Ok(())
        } else {
            Err(IsolationFailure::SlowPeerExitedEarly {
                phase,
                active,
                completed,
                held,
            })
        }
    };

    // 阶段 1：健康的 4 个成员各自拿到首片 ReadyToWrite，不用排在慢成员后面。
    let mut ready = HashSet::new();
    for _ in 0..healthy.len() {
        match rig.next_within(wait_budget) {
            Ok(BlePlatformEvent::ReadyToWrite { peer_id }) => {
                if !healthy_set.contains(&peer_id) || !ready.insert(peer_id) {
                    return Err(IsolationFailure::UnexpectedReadyPeer {
                        phase: "initial batch",
                        peer_id,
                    });
                }
            }
            Ok(event) => {
                return Err(IsolationFailure::UnexpectedEvent {
                    phase: "initial batch",
                    event,
                });
            }
            Err(RecvTimeoutError::Timeout) => {
                return Err(IsolationFailure::HealthyBlocked {
                    phase: "initial batch",
                    received: ready.len(),
                    expected: healthy.len(),
                });
            }
            Err(RecvTimeoutError::Disconnected) => {
                panic!("event channel closed while waiting for healthy ReadyToWrite");
            }
        }
    }
    ensure_slow_still_in_flight("after initial batch")?;
    for peer in healthy {
        let link = rig.fake.link_of(*peer).unwrap();
        assert_eq!(rig.fake.completed_for(link.id), 1);
    }

    // 观察窗口内慢成员仍被扣着，不该产生任何多余事件或误断链。
    match rig.next_within(QUIET) {
        Err(RecvTimeoutError::Timeout) => {}
        Ok(event) => {
            return Err(IsolationFailure::UnexpectedEvent {
                phase: "quiet window",
                event,
            });
        }
        Err(RecvTimeoutError::Disconnected) => {
            panic!("event channel closed during quiet window");
        }
    }
    ensure_slow_still_in_flight("after quiet window")?;

    // 阶段 2：健康成员各自跑完一个 3 片的帧，慢成员全程扣着也不受影响。
    for (i, peer) in healthy.iter().enumerate() {
        let link = rig.fake.link_of(*peer).unwrap();
        for bytes in frame(i as u8) {
            assert_eq!(rig.write(*peer, &bytes), BleWriteResult::Accepted);
            match rig.next_within(wait_budget) {
                Ok(BlePlatformEvent::ReadyToWrite { peer_id }) if peer_id == *peer => {}
                Ok(BlePlatformEvent::ReadyToWrite { peer_id }) => {
                    return Err(IsolationFailure::UnexpectedReadyPeer {
                        phase: "frame transfer",
                        peer_id,
                    });
                }
                Ok(event) => {
                    return Err(IsolationFailure::UnexpectedEvent {
                        phase: "frame transfer",
                        event,
                    });
                }
                Err(RecvTimeoutError::Timeout) => {
                    return Err(IsolationFailure::HealthyBlocked {
                        phase: "frame transfer",
                        received: rig.fake.completed_for(link.id),
                        expected: 4,
                    });
                }
                Err(RecvTimeoutError::Disconnected) => {
                    panic!("event channel closed during frame transfer");
                }
            }
        }
        assert_eq!(
            rig.fake.started_for(link.id).len(),
            4,
            "peer {peer} sent exactly its own fragments"
        );
        assert_eq!(rig.fake.completed_for(link.id), 4);
    }
    ensure_slow_still_in_flight("after healthy frames")?;
    assert_eq!(rig.fake.started_for(slow_link.id), vec![vec![0xAA]]);
    Ok(())
}

#[test]
fn slow_member_write_does_not_delay_healthy_members() {
    let rig = central(STUCK);
    open_members(&rig);
    let (slow, healthy) = (MEMBERS[0], &MEMBERS[1..]);
    let slow_link = rig.fake.link_of(slow).unwrap();

    // 先让慢成员的写真正进入平台在途阻塞态，再提交健康成员的写，彻底排除健康成员抢先完成的假通过。
    rig.fake.hold(slow_link.id);
    assert_eq!(rig.write(slow, &[0xAA]), BleWriteResult::Accepted);
    rig.wait_active(slow_link.id, 1);
    for &peer in healthy {
        assert_eq!(rig.write(peer, &[0xAA]), BleWriteResult::Accepted);
    }

    verify_healthy_progress_while_slow_held(&rig, slow, healthy, WAIT)
        .expect("healthy members must finish independently while slow member stays blocked");

    // 因果完成顺序：全部 16 片健康写已完成，慢成员仍为 0 次完成。
    let healthy_writes = healthy.len() * 4;
    let before_release = rig.fake.completed_order();
    assert_eq!(before_release.len(), healthy_writes);
    assert!(
        !before_release.contains(&slow_link.id),
        "slow member must not have finished before explicit release: {before_release:?}"
    );

    // 慢成员的写终于完成：严格晚于全部健康写，只有它收到 ReadyToWrite；全程没有任何成员被断链。
    rig.fake.release(slow_link.id, SendOutcome::Delivered);
    rig.ready(slow);
    let after_release = rig.fake.completed_order();
    assert_eq!(after_release.len(), healthy_writes + 1);
    assert_eq!(
        after_release.last(),
        Some(&slow_link.id),
        "slow member's completion must strictly follow every healthy member write: {after_release:?}"
    );
    assert!(rig.drain().is_empty(), "no member was dropped");
    assert!(rig.fake.released().is_empty());
    rig.settled();
}

/// 反例守卫：把同一隔离检查跑在单写线程（队头阻塞，复现 #550 旧实现）上，验证检查必定报错。
#[test]
fn head_of_line_blocked_slow_member_fails_the_isolation_check() {
    let (slow, healthy) = (MEMBERS[0], &MEMBERS[1..]);

    // 反例 1：慢成员持续扣留（send_timeout = STUCK）时，健康成员全部卡在单写线程池队列里，
    // 零片进入平台，隔离检查以 HealthyBlocked 明确失败；放行后慢成员排在第一位完成。
    let starved = central_with_send_workers(STUCK, 1);
    open_members(&starved);
    let slow_link = starved.fake.link_of(slow).unwrap();
    starved.fake.hold(slow_link.id);
    assert_eq!(starved.write(slow, &[0xAA]), BleWriteResult::Accepted);
    starved.wait_active(slow_link.id, 1);
    for &peer in healthy {
        assert_eq!(starved.write(peer, &[0xAA]), BleWriteResult::Accepted);
    }
    assert_eq!(
        verify_healthy_progress_while_slow_held(&starved, slow, healthy, QUIET),
        Err(IsolationFailure::HealthyBlocked {
            phase: "initial batch",
            received: 0,
            expected: healthy.len(),
        })
    );
    assert_eq!(starved.core.send_pool_stats().queued, healthy.len());
    assert_eq!(starved.fake.active_for(slow_link.id), 1);
    for &peer in healthy {
        let link = starved.fake.link_of(peer).unwrap();
        assert!(
            starved.fake.started_for(link.id).is_empty(),
            "peer {peer} must still be head-of-line blocked behind slow member"
        );
    }
    starved.fake.release(slow_link.id, SendOutcome::Delivered);
    starved.ready(slow);
    assert_eq!(
        starved.ready_set(healthy.len()),
        healthy.iter().copied().collect()
    );
    assert_eq!(
        starved.fake.completed_order().first(),
        Some(&slow_link.id),
        "in a head-of-line blocked pool, slow completes before any healthy member can run"
    );
    starved.settled();

    // 反例 2：即使给予与正向用例完全相同的 WAIT 预算，单写线程下慢成员先触发可控超时，
    // PeerDisconnected(slow) 必然早于健康成员的 ReadyToWrite，隔离检查以 UnexpectedEvent 失败。
    let timed_out = central_with_send_workers(Duration::from_millis(250), 1);
    open_members(&timed_out);
    let slow_link = timed_out.fake.link_of(slow).unwrap();
    let slow_gen = timed_out.core.open_gen(slow).unwrap();
    timed_out.fake.hold(slow_link.id);
    // 单工作线程 FIFO：按 MEMBERS 顺序提交，slow 必然先占住唯一线程，无需竞争 wait_active。
    for peer in MEMBERS {
        assert_eq!(timed_out.write(peer, &[0xAA]), BleWriteResult::Accepted);
    }
    match verify_healthy_progress_while_slow_held(&timed_out, slow, healthy, WAIT) {
        Err(IsolationFailure::UnexpectedEvent {
            phase: "initial batch",
            event: BlePlatformEvent::PeerDisconnected { peer_id, reason },
        }) => {
            assert_eq!(peer_id, slow);
            assert!(reason.contains("timed out"), "reason: {reason}");
        }
        other => panic!("expected head-of-line timeout disconnect before healthy writes, got {other:?}"),
    }
    assert_eq!(
        timed_out.ready_set(healthy.len()),
        healthy.iter().copied().collect()
    );
    assert_eq!(
        timed_out.fake.completed_order().first(),
        Some(&slow_link.id),
        "healthy writes only ran after the slow peer timed out and exited the single worker"
    );
    timed_out.expect_released(&[(slow, slow_gen)], "timed-out slow member releases its handles");
    timed_out.settled();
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
    // 使用单调计数 started_for 而非瞬时 active_for，并允许 slow 的断链与健康成员 ReadyToWrite
    // 乱序到达，避免 Windows CI 调度超过 400ms 时误判。
    assert!(
        wait_until(WAIT, || rig.fake.started_for(slow_link.id).len() == 1),
        "stalled member's write never reached the platform"
    );
    assert_eq!(
        rig.ready_set_matching(healthy.len()),
        healthy.iter().copied().collect()
    );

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
    rig.wait_active(old.id, 1);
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
