//! #593：Peripheral 首次 start_advertising 异步建树与迟到结果归属（真实核心调度 + 可控替身，三平台跑）。

use super::fake::{peripheral, wait_until, ServerPlan, WAIT};
use super::{ServiceId, MAX_LINK_QUEUE, MAX_LINK_WORKERS};
use crate::{BleAdapterState, BleAdvertisingFailReason, BlePlatformEvent};
use std::time::{Duration, Instant};

const SERVICE_B: ServiceId = 0x1111_2222_3333_4444_5555_6666_7777_8888;

fn next_non_log(rig: &super::fake::Rig, what: &str) -> BlePlatformEvent {
    loop {
        let ev = rig.next(what);
        if !matches!(ev, BlePlatformEvent::Log(_)) {
            return ev;
        }
    }
}

#[test]
fn first_start_advertising_returns_at_once_and_builds_on_bounded_pool() {
    let rig = peripheral(Duration::from_millis(600));
    let caller = std::thread::current().id();
    let service: ServiceId = super::fake::SERVICE;
    rig.fake.hold_server_build(service);

    let t0 = Instant::now();
    assert!(rig.core.start_advertising(service, &[1, 2, 3]), "first start accepted");
    assert!(t0.elapsed() < Duration::from_secs(2), "start_advertising blocked caller for {:?}", t0.elapsed());

    assert!(wait_until(WAIT, || rig.fake.server_attempts(service) == 1), "build task started");
    assert!(!rig.fake.server_ran_on(caller), "GATT build must not run on the calling thread");
    assert_eq!(rig.fake.live_server_ids().len(), 0, "server not installed while platform build held");

    // 同一服务正在建树时重复 start_advertising 幂等受理，不重复建树。
    assert!(rig.core.start_advertising(service, &[1, 2, 3]));
    assert_eq!(rig.fake.server_attempts(service), 1, "in-flight build is deduplicated");

    rig.fake.release_server_build(service, ServerPlan::Succeed);
    assert!(
        wait_until(WAIT, || rig.core.has_cached_server_for(service)),
        "built server becomes cached once platform build finishes"
    );
    assert_eq!(rig.fake.live_server_ids().len(), 1, "exactly one live server provider");
    assert!(
        rig.drain().iter().all(|e| !matches!(e, BlePlatformEvent::AdvertisingFailed { .. })),
        "successful build emits no AdvertisingFailed"
    );

    // stop_advertising 只停广播、保留 GATT 服务与句柄；再播走复用，不重新 CreateAsync 建树。
    rig.core.stop_advertising();
    assert_eq!(rig.fake.stopped_adv_count(), 1, "stop_advertising stops advertisement");
    assert_eq!(rig.fake.live_server_ids().len(), 1, "provider survives stop_advertising");
    assert!(rig.core.start_advertising(service, &[1, 2, 3]), "reuse start accepted");
    assert_eq!(rig.fake.reuse_start_count(), 1, "same service reuses provider");
    assert_eq!(rig.fake.server_attempts(service), 1, "no second GATT build for same service");

    rig.core.shutdown();
    assert!(wait_until(WAIT, || rig.fake.live_server_ids().is_empty()), "shutdown releases cached server");
    rig.settled();
}

#[test]
fn async_gatt_build_failure_emits_advertising_failed_once_and_allows_retry() {
    let rig = peripheral(Duration::from_millis(600));
    let service: ServiceId = super::fake::SERVICE;
    rig.fake.plan_server(
        service,
        ServerPlan::Fail {
            step: "CreateAsync",
            detail: "synthetic CreateAsync failure",
            adapter_state: None,
            kind: BleAdvertisingFailReason::GattSetupFailed,
        },
    );

    assert!(rig.core.start_advertising(service, &[1, 2]), "async build is accepted");
    assert_eq!(
        next_non_log(&rig, "AdvertisingFailed(GattSetupFailed)"),
        BlePlatformEvent::AdvertisingFailed { reason: BleAdvertisingFailReason::GattSetupFailed }
    );
    assert!(!rig.core.has_cached_server_for(service), "failed build never installs server");
    assert_eq!(rig.fake.live_server_ids().len(), 0, "partial handles cleaned by transport");

    // 允许立刻重试并成功。
    rig.fake.plan_server(service, ServerPlan::Succeed);
    assert!(rig.core.start_advertising(service, &[1, 2, 3]), "retry accepted after async failure");
    assert!(wait_until(WAIT, || rig.core.has_cached_server_for(service)), "retry builds server");
    assert_eq!(rig.fake.live_server_ids().len(), 1);
    assert!(
        rig.drain().iter().all(|e| !matches!(e, BlePlatformEvent::AdvertisingFailed { .. })),
        "no extra AdvertisingFailed after successful retry"
    );

    // 复用路径同步启动失败：start_advertising 返回 false，不发异步 AdvertisingFailed。
    rig.core.stop_advertising();
    rig.fake.plan_reuse_start_fail(true);
    assert!(!rig.core.start_advertising(service, &[1, 2, 3]), "reuse start failure returns false synchronously");
    assert!(
        rig.drain().iter().all(|e| !matches!(e, BlePlatformEvent::AdvertisingFailed { .. })),
        "synchronous reuse failure is reported by return value, not async event"
    );
    rig.core.shutdown();
    rig.settled();
}

#[test]
fn adapter_level_gatt_build_failure_also_reports_adapter_state() {
    let rig = peripheral(Duration::from_millis(600));
    let service: ServiceId = super::fake::SERVICE;
    rig.fake.plan_server(
        service,
        ServerPlan::Fail {
            step: "CreateAsync",
            detail: "DisabledByPolicy",
            adapter_state: Some(BleAdapterState::Unauthorized),
            kind: BleAdvertisingFailReason::GattSetupFailed,
        },
    );

    assert!(rig.core.start_advertising(service, &[1]));
    assert_eq!(
        next_non_log(&rig, "AdvertisingFailed"),
        BlePlatformEvent::AdvertisingFailed { reason: BleAdvertisingFailReason::GattSetupFailed }
    );
    assert_eq!(
        next_non_log(&rig, "AdapterStateChanged(Unauthorized)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::Unauthorized)
    );
    assert_eq!(rig.core.adapter_state(), BleAdapterState::Unauthorized);
    assert!(!rig.core.start_advertising(service, &[1]), "no advertising while unauthorized");
    rig.core.shutdown();
    rig.settled();
}

#[test]
fn stop_or_supersede_during_gatt_build_silently_releases_late_handles_and_drops_late_failures() {
    // 场景 1：建树途中上层主动 stop_advertising → 迟到成功不安装、句柄归还、不发 AdvertisingFailed。
    let rig = peripheral(Duration::from_millis(600));
    let service: ServiceId = super::fake::SERVICE;
    rig.fake.hold_server_build(service);
    assert!(rig.core.start_advertising(service, &[1]));
    assert!(wait_until(WAIT, || rig.fake.server_attempts(service) == 1));
    rig.core.stop_advertising();
    rig.fake.release_server_build(service, ServerPlan::SucceedIgnoringCancel);
    assert!(wait_until(WAIT, || rig.fake.released_server_ids().len() == 1), "late server released");
    assert!(!rig.core.has_cached_server_for(service), "stopped build never becomes active");
    assert_eq!(rig.fake.live_server_ids().len(), 0);
    assert!(
        rig.drain().iter().all(|e| !matches!(e, BlePlatformEvent::AdvertisingFailed { .. })),
        "intentional stop never produces async AdvertisingFailed"
    );
    rig.core.shutdown();
    rig.settled();

    // 场景 2：建树途中换了服务 UUID（新代次生效），旧代次迟到失败绝不误伤新广播。
    let rig = peripheral(Duration::from_millis(600));
    let a = service;
    let b = SERVICE_B;
    rig.fake.hold_server_build(a);
    assert!(rig.core.start_advertising(a, &[1]));
    assert!(wait_until(WAIT, || rig.fake.server_attempts(a) == 1));

    rig.fake.plan_server(
        b,
        ServerPlan::Succeed,
    );
    assert!(rig.core.start_advertising(b, &[2]), "newer service build accepted");
    // 旧代次 a 此刻才以失败收尾：因为 a 已不是核心现役 gen，绝不上报 AdvertisingFailed。
    rig.fake.release_server_build(
        a,
        ServerPlan::Fail {
            step: "CreateCharacteristicAsync",
            detail: "late failure from superseded build",
            adapter_state: None,
            kind: BleAdvertisingFailReason::GattSetupFailed,
        },
    );
    assert!(wait_until(WAIT, || rig.core.has_cached_server_for(b)), "newer service B installed");
    assert_eq!(rig.core.lock().adv.server_service, Some(b), "active server is service B");
    assert!(
        rig.drain().iter().all(|e| matches!(e, BlePlatformEvent::Log(_))),
        "superseded build failure emits no non-Log event (only B's build log may appear)"
    );
    assert_eq!(rig.fake.live_server_ids().len(), 1, "exactly one live GATT server remains");
    rig.core.shutdown();
    rig.settled();

    // 场景 3：建树途中射频关闭 → still_wanted 变 false，工作线程在步骤间收手且迟到的句柄被释放。
    let rig = peripheral(Duration::from_millis(600));
    rig.fake.hold_server_build(service);
    assert!(rig.core.start_advertising(service, &[1]));
    assert!(wait_until(WAIT, || rig.fake.server_attempts(service) == 1));
    rig.core.adapter_state_changed(BleAdapterState::PoweredOff);
    assert_eq!(
        next_non_log(&rig, "AdapterStateChanged(PoweredOff)"),
        BlePlatformEvent::AdapterStateChanged(BleAdapterState::PoweredOff)
    );
    rig.fake.release_server_build(service, ServerPlan::SucceedIgnoringCancel);
    assert!(
        wait_until(WAIT, || rig.fake.released_server_ids().len() == 1),
        "radio-off build's late Ok handles are returned by core"
    );
    rig.core.shutdown();
    assert!(wait_until(WAIT, || rig.fake.live_server_ids().is_empty()));
    rig.settled();
}

#[test]
fn shutdown_during_gatt_build_releases_late_server_and_stays_silent() {
    let rig = peripheral(Duration::from_millis(600));
    let service: ServiceId = super::fake::SERVICE;
    rig.fake.hold_server_build(service);
    assert!(rig.core.start_advertising(service, &[1]));
    assert!(wait_until(WAIT, || rig.fake.server_attempts(service) == 1));
    rig.core.shutdown();
    rig.fake.release_server_build(service, ServerPlan::SucceedIgnoringCancel);
    rig.settled();
    assert_eq!(rig.fake.live_server_ids().len(), 0);
    assert_eq!(rig.fake.released_server_ids().len(), 1, "late server handle handed back even after shutdown");
    assert!(rig.drain().is_empty(), "no events after shutdown");
}

#[test]
fn non_peripheral_and_full_pool_are_rejected_cleanly() {
    // Central 角色不能走 Peripheral 广播接口。
    let central = super::fake::central_with(super::Timings::for_tests());
    assert!(!central.core.start_advertising(super::fake::SERVICE, &[1]));
    assert_eq!(central.fake.total_server_attempts(), 0);
    central.settled();

    // 线程池被占满时：新建树同步返回 false（上层当场拿 advertisingFailed），不伪装成已受理后无限排队。
    // 严格三步确定性：① 先用 W 个任务占满全部工作线程并等它们都进入被扣住的建树；
    // ② 再往队列放满 Q 个任务（此时无工作线程能取任务，队列只增不减，必全部受理）；
    // ③ 第 W+Q+1 个必被池拒收，当场返回 false 且不进入传输层。
    let rig = peripheral(Duration::from_millis(600));
    let hold_service = |i: usize| -> ServiceId { 0x1000 + i as ServiceId };
    for i in 0..(MAX_LINK_WORKERS + MAX_LINK_QUEUE + 1) {
        rig.fake.hold_server_build(hold_service(i));
    }
    for i in 0..MAX_LINK_WORKERS {
        assert!(rig.core.start_advertising(hold_service(i), &[1]), "worker job {i} accepted");
    }
    assert!(
        wait_until(WAIT, || {
            rig.core.link_pool_stats().workers == MAX_LINK_WORKERS
                && rig.fake.total_server_attempts() == MAX_LINK_WORKERS
        }),
        "all pool workers entered held builds: {:?}",
        rig.core.link_pool_stats()
    );
    for i in MAX_LINK_WORKERS..(MAX_LINK_WORKERS + MAX_LINK_QUEUE) {
        assert!(rig.core.start_advertising(hold_service(i), &[1]), "queued job {i} fits in queue");
    }
    assert_eq!(rig.core.link_pool_stats().queued, MAX_LINK_QUEUE);
    let overflow = hold_service(MAX_LINK_WORKERS + MAX_LINK_QUEUE);
    assert!(!rig.core.start_advertising(overflow, &[1]), "pool overflow rejected immediately with false");
    assert_eq!(rig.fake.total_server_attempts(), MAX_LINK_WORKERS, "overflow never entered transport build");
    assert_eq!(rig.fake.server_attempts(overflow), 0);
    assert_eq!(rig.core.link_pool_stats().rejected, 1, "overflow is recorded as one pool rejection");

    rig.core.shutdown();
    for i in 0..(MAX_LINK_WORKERS + MAX_LINK_QUEUE) {
        rig.fake.release_server_build(hold_service(i), ServerPlan::Succeed);
    }
    assert!(wait_until(WAIT, || rig.fake.live_server_ids().is_empty()));
    assert!(rig.drain().iter().all(|e| !matches!(e, BlePlatformEvent::AdvertisingFailed { .. })),
            "superseded/shut-down jobs never report AdvertisingFailed");
    rig.settled();

    // 池关闭后也不再受理。
    assert!(!rig.core.start_advertising(overflow, &[1]));
}
