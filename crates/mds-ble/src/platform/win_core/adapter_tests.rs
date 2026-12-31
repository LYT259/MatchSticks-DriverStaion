//! #552：射频状态与蓝牙错误码的映射、扫描异常停止的判定、后台恢复与重启的有界退避。
//! 真实实现 + 可控 WinRT 替身，三平台都跑。

use super::adapter::{
    adapter_state_for_radio, BtErrorKind, RadioKind, RECOVERY_BACKOFF, SCAN_RESTART_BACKOFF,
};
use super::fake::{central_with, central_with_state, wait_until, Rig, SERVICE, STUCK, WAIT};
use super::Timings;
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::time::{Duration, Instant};

const A: u64 = 0xA000;

fn central() -> Rig {
    central_with(Timings {
        send_timeout: STUCK,
        ..Timings::for_tests()
    })
}

/// 启动时没读到射频的后端：初始状态由调用方指定。
fn central_starting_at(state: BleAdapterState) -> Rig {
    central_with_state(state, Timings {
        send_timeout: STUCK,
        ..Timings::for_tests()
    })
}

// ---------------------------------------------------------------------------
// 映射：fail-closed，权限 / 策略 / 不支持 / 射频关闭分开
// ---------------------------------------------------------------------------

#[test]
fn radio_state_is_only_powered_on_when_the_radio_says_so() {
    assert_eq!(adapter_state_for_radio(Some(RadioKind::On), true), BleAdapterState::PoweredOn);
    // 没拿到 Radio 句柄、状态读不出来（None），或者 Off / Disabled / Unknown：一律 PoweredOff。
    for radio in [None, Some(RadioKind::Off), Some(RadioKind::Disabled), Some(RadioKind::Unknown)] {
        assert_eq!(
            adapter_state_for_radio(radio, true),
            BleAdapterState::PoweredOff,
            "{radio:?} must never be reported as PoweredOn"
        );
    }
    // 适配器不支持低能耗蓝牙：射频开着也没用。
    assert_eq!(adapter_state_for_radio(Some(RadioKind::On), false), BleAdapterState::Unsupported);
    assert_eq!(adapter_state_for_radio(None, false), BleAdapterState::Unsupported);
}

#[test]
fn bluetooth_errors_separate_permission_policy_and_support_from_a_plain_failure() {
    for kind in [
        BtErrorKind::DisabledByPolicy,
        BtErrorKind::ConsentRequired,
        BtErrorKind::AccessDenied,
    ] {
        assert_eq!(kind.adapter_state(), Some(BleAdapterState::Unauthorized), "{kind:?}");
    }
    for kind in [BtErrorKind::NotSupported, BtErrorKind::TransportNotSupported] {
        assert_eq!(kind.adapter_state(), Some(BleAdapterState::Unsupported), "{kind:?}");
    }
    for kind in [BtErrorKind::RadioNotAvailable, BtErrorKind::DisabledByUser] {
        assert_eq!(kind.adapter_state(), Some(BleAdapterState::PoweredOff), "{kind:?}");
    }
    // 只说明这一次操作失败的错误不能拿去改适配器状态。
    for kind in [
        BtErrorKind::Success,
        BtErrorKind::ResourceInUse,
        BtErrorKind::DeviceNotConnected,
        BtErrorKind::OtherError,
        BtErrorKind::Unknown,
    ] {
        assert_eq!(kind.adapter_state(), None, "{kind:?}");
    }
    // 每一类都要有自己的名字，日志里分得清。
    let all = [
        BtErrorKind::Success,
        BtErrorKind::RadioNotAvailable,
        BtErrorKind::ResourceInUse,
        BtErrorKind::DeviceNotConnected,
        BtErrorKind::OtherError,
        BtErrorKind::DisabledByPolicy,
        BtErrorKind::NotSupported,
        BtErrorKind::DisabledByUser,
        BtErrorKind::ConsentRequired,
        BtErrorKind::TransportNotSupported,
        BtErrorKind::AccessDenied,
        BtErrorKind::Unknown,
    ];
    let labels: Vec<&str> = all.iter().map(|k| k.label()).collect();
    for (i, a) in labels.iter().enumerate() {
        for b in &labels[i + 1..] {
            assert_ne!(a, b);
        }
    }
}

#[test]
fn an_adapter_level_error_from_a_platform_call_moves_the_adapter_state_exactly_like_the_radio() {
    let rig = central();
    let peer = rig.admit(A);
    rig.open(peer);
    // GattServiceProvider::CreateAsync 之类报 DisabledByPolicy：适配层把映射结果交给核心，
    // 核心像射频关闭一样摘链、关门闩、发一条事件。
    let state = BtErrorKind::DisabledByPolicy.adapter_state().unwrap();
    rig.core.adapter_state_changed(state);
    assert_eq!(rig.next("AdapterStateChanged(Unauthorized)"), BlePlatformEvent::AdapterStateChanged(BleAdapterState::Unauthorized));
    assert!(matches!(rig.disconnect_reason(peer), r if r.contains("link dropped")));
    assert_eq!(rig.write(peer, &[1]), BleWriteResult::Unavailable);
    // 操作级别的错误不改状态：重复报同一个状态也不会再发事件。
    assert!(BtErrorKind::ResourceInUse.adapter_state().is_none());
    rig.core.adapter_state_changed(BleAdapterState::Unauthorized);
    rig.quiet("an unchanged adapter state is not reported twice");
    rig.settled();
}

// ---------------------------------------------------------------------------
// 扫描异常停止 vs 主动停止
// ---------------------------------------------------------------------------

#[test]
fn an_abnormal_scan_stop_is_told_apart_from_an_intentional_one() {
    let rig = central();
    // 没在扫描时 watcher 的一声「停了」（早就换掉的旧 watcher 迟到）：不算异常。
    assert!(!rig.core.scan_stopped(1));

    // 正在进行的一代被系统停了：异常。核心把这一代作废，迟到的发现结果不再上报。
    let first = rig.scan();
    rig.fake.hold_meta(A);
    rig.discover(first, A);
    assert!(wait_until(WAIT, || rig.fake.meta_reads(A) == 1));
    assert!(rig.core.scan_stopped(first), "the live scan being stopped is abnormal");
    assert!(!rig.core.scan_is_live(first));
    rig.fake.release_meta(A, Ok(()));
    rig.quiet("a result from the aborted scan is dropped");
    rig.discover(first, 0xB000);
    assert_eq!(rig.fake.meta_reads(0xB000), 0, "an aborted scan claims nothing");

    // 我们主动停的：核心先作废，watcher 随后报「停了」不算异常。
    let second = rig.scan();
    rig.core.stop_scan();
    assert!(!rig.core.scan_stopped(second), "our own stop is not abnormal");

    // 旧 watcher 的迟到通知碰上新扫描在跑：不能把新扫描当成异常停掉。
    let third = rig.scan();
    assert!(!rig.core.scan_stopped(first));
    assert!(!rig.core.scan_stopped(second));
    assert!(rig.core.scan_is_live(third));
    rig.discover(third, 0xB000);
    let peer_b = rig.core.peer_id_for_addr(0xB000).unwrap();
    rig.expect_discovered(peer_b);
    rig.quiet("the new scan keeps running");
    rig.settled();
}

#[test]
fn an_abnormal_stop_that_reports_a_radio_error_moves_the_adapter_state_like_the_radio_would() {
    let rig = central();
    let scan = rig.scan();
    // watcher 带着 DisabledByUser 停了：射频被用户关掉 → PoweredOff，上层据此停掉假扫描。
    assert!(rig.core.scan_stopped(scan));
    let state = BtErrorKind::DisabledByUser.adapter_state().unwrap();
    rig.core.adapter_state_changed(state);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOff)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff)
    );
    // 射频不可用时开不了扫描，广告也认领不了。
    assert_eq!(rig.core.start_scan(SERVICE), None, "no scanning while the radio is off");
    rig.discover(scan, A);
    assert_eq!(rig.fake.meta_reads(A), 0);
    rig.quiet("nothing is claimed while the radio is off");
    // 策略禁用是另一类：Unauthorized，不是 Unsupported，也不是 PoweredOff。
    let state = BtErrorKind::DisabledByPolicy.adapter_state().unwrap();
    rig.core.adapter_state_changed(state);
    assert_eq!(
        rig.next("AdapterStateChanged(Unauthorized)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::Unauthorized)
    );
    rig.settled();
}

#[test]
fn only_an_aborted_scan_is_restarted_and_never_after_the_user_intervenes() {
    let rig = central();
    assert_eq!(rig.core.restart_scan(SERVICE), None, "nothing has been aborted");
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first), "abnormal");
    let second = rig.core.restart_scan(SERVICE).expect("an aborted scan may be restarted");
    assert!(second > first && rig.core.scan_is_live(second));
    assert_eq!(rig.core.restart_scan(SERVICE), None, "one restart per abort");

    // watcher 没起来：保留「被系统停的」记号时后台恢复还能再试；上层明确要求的那次失败后就不保留。
    assert!(rig.core.scan_stopped(second));
    let third = rig.core.restart_scan(SERVICE).unwrap();
    assert!(rig.core.scan_launch_failed(third, true));
    assert!(!rig.core.scan_is_live(third));
    let fourth = rig.core.restart_scan(SERVICE).expect("the aborted mark was kept");
    assert!(rig.core.scan_launch_failed(fourth, false));
    assert_eq!(rig.core.restart_scan(SERVICE), None, "a failed explicit start is not retried");

    // 异常停止后上层主动停扫或另外开扫：按上层的意图来，不再自动重启。
    let fifth = rig.scan();
    assert!(rig.core.scan_stopped(fifth));
    rig.core.stop_scan();
    assert!(!rig.core.scan_stopped(fifth), "our own stop is not an abnormal stop");
    assert_eq!(rig.core.restart_scan(SERVICE), None, "the user stopped scanning");
    let sixth = rig.scan();
    assert!(rig.core.scan_stopped(sixth));
    let _seventh = rig.scan();
    assert!(!rig.core.scan_stopped(sixth), "an old watcher's late stop is not an abnormal stop");
    assert_eq!(rig.core.restart_scan(SERVICE), None, "the user already started a new scan");
    rig.core.shutdown();
    assert!(rig.core.scan_stopped(_seventh) == false, "nothing is abnormal after shutdown");
}

// ---------------------------------------------------------------------------
// #616：过期的异步启动失败绝不取消新一代扫描，也绝不重新激活已主动停掉的扫描
// ---------------------------------------------------------------------------

#[test]
fn a_stale_launch_failure_never_cancels_a_newer_live_scan() {
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    let second = rig.core.restart_scan(SERVICE).expect("aborted scan restarts");

    // 第 2 代还在创建 watcher 期间：上层先主动停扫、记录新请求，再开第 3 代。
    rig.core.stop_scan();
    rig.core.note_scan_requested();
    let third = rig.scan();
    assert!(third > second && rig.core.scan_is_live(third), "gen {third} is live");

    // 第 2 代迟到的启动失败现在才到。
    assert!(!rig.core.scan_launch_failed(second, true), "stale gen failure is rejected");
    assert!(
        rig.core.scan_is_live(third),
        "a stale gen-{second} launch failure must never cancel live gen {third}"
    );
    assert!(!rig.core.scan_is_live(second), "old gen {second} stays dead");

    // 第 3 代的发现照常上报。
    rig.discover(third, A);
    let peer = rig.core.peer_id_for_addr(A).unwrap();
    rig.expect_discovered(peer);
    rig.settled();
}

#[test]
fn a_stale_launch_failure_never_revives_a_stopped_scan() {
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    let second = rig.core.restart_scan(SERVICE).expect("aborted scan restarts");

    // 第 2 代还在创建 watcher 期间上层主动停扫。
    rig.core.stop_scan();
    assert!(!rig.core.scan_is_live(second));
    assert_eq!(rig.core.restart_scan(SERVICE), None, "stopped by user: no auto restart");

    // 第 2 代迟到的启动失败不得把 aborted 重新置回 true。
    assert!(!rig.core.scan_launch_failed(second, true), "stale gen failure is rejected");
    assert!(!rig.core.scan_is_live(second), "stopped scan stays inactive");
    assert_eq!(
        rig.core.restart_scan(SERVICE),
        None,
        "a late launch failure from gen {second} must not re-arm auto restart"
    );
    rig.quiet("no scan event is resurrected");
    rig.settled();
}

// ---------------------------------------------------------------------------
// #603：平台扫描停止且不再自动重启（适配器仍 PoweredOn）时上报 ScanningStopped
// ---------------------------------------------------------------------------

#[test]
fn an_abandoned_scan_reports_scanning_stopped_once_and_only_when_still_unattended() {
    use crate::BleScanStopReason;

    // 1. 异常停止 → 放弃重启：恰好一条 ScanningStopped，之后绝不重复。
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    assert!(rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    assert_eq!(
        rig.next("ScanningStopped(RestartBudgetExhausted)"),
        BlePlatformEvent::ScanningStopped { reason: BleScanStopReason::RestartBudgetExhausted }
    );
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::AbnormalStop));
    rig.quiet("abandoned scan stop is reported once per episode");
    rig.settled();

    // 2. 异常停止后上层主动停扫：不报 ScanningStopped。
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    rig.core.stop_scan();
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    rig.quiet("user stop never reports an extra scan-stopped event");
    rig.settled();

    // 3. 异常停止后上层另开新扫描：旧事件的任务不得对新扫描发 ScanningStopped。
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    let second = rig.scan();
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    assert!(rig.core.scan_is_live(second));
    rig.quiet("a newer live scan is not reported as stopped");
    rig.settled();

    // 4. 射频先关了（走 AdapterStateChanged）或后来又恢复：都不补发 ScanningStopped。
    let rig = central();
    let first = rig.scan();
    assert!(rig.core.scan_stopped(first));
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOff)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff)
    );
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOn)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOn)
    );
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    rig.quiet("radio power cycle owns recovery via AdapterStateChanged, not ScanningStopped");
    rig.settled();

    // 5. 显式开扫当场失败（上层已从 start_scanning=false 同步得知）：不重复发异步 ScanningStopped。
    //    自动重启失败（保留 aborted）且后续预算耗尽：发 RestartBudgetExhausted。
    let rig = central();
    let explicit = rig.scan();
    assert!(rig.core.scan_launch_failed(explicit, false));
    assert!(!rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));

    let s1 = rig.scan();
    assert!(rig.core.scan_stopped(s1));
    let s2 = rig.core.restart_scan(SERVICE).unwrap();
    assert!(rig.core.scan_launch_failed(s2, true));
    assert!(rig.core.notify_scan_abandoned(BleScanStopReason::RestartBudgetExhausted));
    assert_eq!(
        rig.next("ScanningStopped after auto-restart launch failure"),
        BlePlatformEvent::ScanningStopped { reason: BleScanStopReason::RestartBudgetExhausted }
    );

    // 外设角色永不发 Central 扫描停止事件。
    let periph = super::fake::peripheral(STUCK);
    assert!(!periph.core.notify_scan_abandoned(BleScanStopReason::AbnormalStop));
    rig.settled();
}

// ---------------------------------------------------------------------------
// 有界恢复：不会无限重试，停机即止
// ---------------------------------------------------------------------------

#[test]
fn scan_restarts_back_off_are_bounded_and_only_an_explicit_request_resets_the_budget() {
    let rig = central();
    let delays: Vec<Duration> = std::iter::from_fn(|| rig.core.scan_restart_delay()).collect();
    assert_eq!(delays, SCAN_RESTART_BACKOFF.to_vec());
    assert_eq!(rig.core.scan_restart_delay(), None, "no infinite restart loop");

    // 自动重启本身（start_scan）不重置预算；只有上层明确要求扫描才重置。
    rig.core.note_scan_requested();
    assert_eq!(rig.core.scan_restart_delay(), Some(SCAN_RESTART_BACKOFF[0]));
    rig.core.start_scan(SERVICE).unwrap();
    assert_eq!(rig.core.scan_restart_delay(), Some(SCAN_RESTART_BACKOFF[1]));
    rig.core.note_scan_requested();
    assert_eq!(rig.core.scan_restart_delay(), Some(SCAN_RESTART_BACKOFF[0]));

    rig.core.shutdown();
    assert_eq!(rig.core.scan_restart_delay(), None, "nothing is scheduled after shutdown");
}

#[test]
fn radio_recovery_probes_back_off_and_stop_once_the_radio_is_back() {
    let off = central_starting_at(BleAdapterState::PoweredOff);
    let delays: Vec<Duration> = std::iter::from_fn(|| off.core.recovery_probe_delay()).collect();
    assert_eq!(delays, RECOVERY_BACKOFF.to_vec(), "bounded number of probes");
    assert_eq!(off.core.recovery_probe_delay(), None, "no infinite probing");

    let back = central_starting_at(BleAdapterState::PoweredOff);
    assert_eq!(back.core.recovery_probe_delay(), Some(RECOVERY_BACKOFF[0]));
    back.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert_eq!(
        back.next("AdapterStateChanged(PoweredOn)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOn)
    );
    assert_eq!(back.core.recovery_probe_delay(), None, "the radio is back: stop probing");
    // 射频回来之后扫描与建链照常。
    let scan = back.scan();
    back.discover(scan, A);
    let peer = back.core.peer_id_for_addr(A).unwrap();
    back.expect_discovered(peer);
    back.open(peer);
    back.settled();

    let dying = central_starting_at(BleAdapterState::PoweredOff);
    assert_eq!(dying.core.recovery_probe_delay(), Some(RECOVERY_BACKOFF[0]));
    dying.core.shutdown();
    assert_eq!(dying.core.recovery_probe_delay(), None, "shutdown ends recovery");
    dying.settled();
}

#[test]
fn a_radio_that_comes_back_after_startup_is_reported_once_and_unlocks_the_backend() {
    let rig = central_starting_at(BleAdapterState::PoweredOff);
    let peer = rig.admit(A);
    assert!(!rig.core.open_link(peer), "no link setup while the radio is off");
    assert!(rig.drain().iter().all(|ev| matches!(ev, BlePlatformEvent::Log(_))));
    assert_eq!(rig.core.start_scan(SERVICE), None);
    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert_eq!(
        rig.next("AdapterStateChanged(PoweredOn)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOn)
    );
    rig.quiet("exactly one event for the recovery");
    rig.open(peer);
    let scan = rig.scan();
    rig.discover(scan, 0xB000);
    let peer_b = rig.core.peer_id_for_addr(0xB000).unwrap();
    rig.expect_discovered(peer_b);
    rig.settled();
}

#[test]
fn recovery_sleep_returns_as_soon_as_the_backend_shuts_down() {
    let rig = central();
    let core = std::sync::Arc::clone(&rig.core);
    let sleeper = std::thread::spawn(move || core.sleep(Duration::from_secs(30)));
    std::thread::sleep(Duration::from_millis(80));
    let t0 = Instant::now();
    rig.core.shutdown();
    sleeper.join().unwrap();
    assert!(
        t0.elapsed() < Duration::from_secs(5),
        "a shutdown must interrupt a backoff sleep promptly, took {:?}",
        t0.elapsed()
    );
}

#[test]
fn radio_changes_after_shutdown_or_duplicates_never_emit_events() {
    let rig = central_starting_at(BleAdapterState::PoweredOn);
    rig.core.shutdown();
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    rig.core.adapter_state_changed(BleAdapterState::PoweredOn);
    assert!(!rig.core.scan_stopped(1));
    assert!(rig.drain().is_empty(), "a shut-down backend is silent");
}
