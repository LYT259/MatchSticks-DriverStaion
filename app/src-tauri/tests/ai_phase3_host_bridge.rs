use matchsticks_driver_station_lib::{ai, ffi::{Core, GLOBAL_STOP, LifecycleMonitor, Lifecycle}};
use serde_json::{json, Value};

fn invoke(core: &Core, op: &str, args: Value) -> Value {
    serde_json::from_str(&core.ai_call(op, &args.to_string()).unwrap()).unwrap()
}

#[test]
fn registered_host_contract() {
    macro_rules! commands {
        ($($id:ident => [$($key:literal),*]),* $(,)?) => {{
            let mut expected = Vec::new();
            $(
                let md = tauri::command_metadata!(matchsticks_driver_station_lib::ai::$id);
                assert_eq!(md.name, stringify!($id));
                assert_eq!(md.arguments, &["state", "window", $($key),*]);
                expected.push(stringify!($id));
            )*
            let registered: Vec<_> = include_str!("../src/lib.rs").lines()
                .filter_map(|line| line.trim().strip_prefix("ai::"))
                .map(|s| s.trim_end_matches(',')).collect();
            assert_eq!(registered, expected);
        }}
    }
    commands! {
        ai_snapshot => [], ai_policy_update => ["policy"], ai_listen => [],
        ai_decide => ["requestId", "approve"], ai_pause => [], ai_resume => [], ai_cutoff => [],
        ai_audit_page => ["before","limit"], ai_audit_export => ["before","limit"],
        ai_cli_health => [], ai_cli_install => [], ai_cli_uninstall => [],
    }
    assert!(serde_json::from_value::<ai::Policy>(json!({"level":"simOnly","approved":true})).is_err());
    assert!(serde_json::from_value::<ai::Policy>(json!({"level":"simOnly","guardrails":{"allowRealRobot":"yes"}})).is_err());
}

#[test]
fn bridge_denies_privilege_and_never_resets_estop() {
    let core = Core::new().unwrap();
    let sim = json!({"level":"simOnly"});
    assert_eq!(invoke(&core,"snapshot",json!({}))["data"]["policy"]["level"], "off");
    core.set_probe_session(true);
    assert_eq!(invoke(&core,"policy_update",sim.clone())["ok"], false);
    core.set_global_stop_state(GLOBAL_STOP::READY);
    core.set_lifecycle_monitor(LifecycleMonitor::ACTIVE);
    assert_eq!(core.push_joysticks(r#"[{"axes":[1],"buttons":0,"buttonCount":0}]"#), 0);
    assert_eq!(invoke(&core,"policy_update",sim.clone())["ok"], false);
    assert_eq!(core.push_joysticks("[]"), 0);
    assert_eq!(invoke(&core,"policy_update",sim)["ok"], true);
    assert_eq!(invoke(&core,"policy_update",json!({"level":"fullAccess"}))["ok"], false);
    for op in ["enable","approve","estop_reset","policy_set","nt.set"] {
        assert_eq!(invoke(&core,op,json!({}))["ok"], false);
    }
    assert!(core.ai_call("pause\0","{}").is_none());
    assert!(core.ai_call("snapshot","{").unwrap().contains("\"ok\":false"));
    core.lifecycle_disable(Lifecycle::SCREEN_LOCKED);
    assert_eq!(invoke(&core,"snapshot",json!({}))["data"]["paused"], true);
    core.trigger_estop();
    assert_eq!(invoke(&core,"resume",json!({}))["ok"], false);
    assert_eq!(invoke(&core,"policy_update",json!({"level":"readOnly"}))["ok"], true);
    for op in ["pause","cutoff"] {
        assert_eq!(invoke(&core,op,json!({}))["ok"], true);
        assert_eq!(core.status().unwrap()["enabled"], false);
        assert_eq!(core.status().unwrap()["estopLatched"], true);
    }
    assert_eq!(invoke(&core,"snapshot",json!({}))["data"]["policy"]["level"], "off");
}

#[test]
fn policy_guardrails_round_trip_without_resetting_limits() {
    let settings = json!({"level":"askBeforeAct","guardrails":{
        "allowRealRobot":false,"maxEnableDurationSeconds":5.0,"leaseIntervalSeconds":0.5,
        "maxStickMagnitude":0.25,"allowedModes":["teleop"],"allowVirtualInput":true,
        "allowNT4Write":true,"nt4WritePrefixAllowlist":["/Tuning/"],"requirePerEnableApproval":true,
        "allowRestartRobotCode":false,"allowRebootRoboRIO":false,"idleRevokeSeconds":60.0
    }});
    let policy: ai::Policy = serde_json::from_value(settings.clone()).unwrap();
    assert_eq!(serde_json::to_value(policy).unwrap(), settings);
    for bad in [
        json!({"level":"askBeforeAct","guardrails":null}),
        json!({"level":"simOnly","guardrails":{"maxStickMagnitude":null}}),
        json!({"level":"readOnly","guardrails":{"allowNt4Write":true}}),
    ] {
        assert!(serde_json::from_value::<ai::Policy>(bad).is_err());
    }
    let core = Core::new().unwrap();
    core.set_global_stop_state(GLOBAL_STOP::READY);
    core.set_lifecycle_monitor(LifecycleMonitor::ACTIVE);
    let updated = invoke(&core, "policy_update", settings.clone());
    assert_eq!(updated["data"]["policy"]["guardrails"], settings["guardrails"]);
    core.push_joysticks(r#"[{"axes":[1],"buttons":0,"buttonCount":0}]"#);
    let mut raised = settings.clone();
    raised["guardrails"]["maxStickMagnitude"] = json!(0.5);
    assert_eq!(invoke(&core, "policy_update", raised)["ok"], false);
    let mut lowered = settings;
    lowered["guardrails"]["maxStickMagnitude"] = json!(0.1);
    let result = invoke(&core, "policy_update", lowered);
    assert_eq!(result["data"]["safety"]["enabled"], false);
    assert_eq!(result["data"]["lastStop"], "policy_tightened");
    assert_eq!(invoke(&core, "cutoff", json!({}))["data"]["policy"]["level"], "off");
}

#[test]
fn cli_health_always_returns_structured_diagnostics() {
    let core = Core::new().unwrap();
    let res = invoke(&core, "cli_health", json!({}));
    assert_eq!(res["ok"], true, "cli_health must not fail the whole envelope: {res}");
    let data = &res["data"];
    for key in [
        "installed",
        "binaryAvailable",
        "onPath",
        "shadowed",
        "healthy",
        "listening",
        "tokenReady",
    ] {
        assert!(data[key].is_boolean(), "missing boolean field {key}: {data}");
    }
    assert!(data["authenticatedSessions"].is_i64(), "missing integer authenticatedSessions: {data}");
    assert!(
        data.get("pathIssue").is_some_and(|v| v.is_null() || v.is_string()),
        "missing nullable string pathIssue: {data}"
    );
    assert_eq!(data["listening"], false);
    assert_eq!(data["tokenReady"], false);
    assert_eq!(data["authenticatedSessions"], 0);
}

#[test]
fn concurrent_pause_and_cutoff_are_not_blocked_by_ordinary_calls() {
    use std::sync::Arc;
    use std::thread;

    let core = Arc::new(Core::new().unwrap());
    core.set_global_stop_state(GLOBAL_STOP::READY);
    core.set_lifecycle_monitor(LifecycleMonitor::ACTIVE);
    assert_eq!(invoke(&core, "policy_update", json!({"level": "simOnly"}))["ok"], true);

    let c1 = Arc::clone(&core);
    let c2 = Arc::clone(&core);
    let c3 = Arc::clone(&core);

    let t1 = thread::spawn(move || {
        for _ in 0..20 {
            let _ = invoke(&c1, "snapshot", json!({}));
            let _ = invoke(&c1, "decide", json!({"requestId": "nonexistent", "approve": true}));
        }
    });
    let t2 = thread::spawn(move || {
        assert_eq!(invoke(&c2, "pause", json!({}))["ok"], true);
    });
    let t3 = thread::spawn(move || {
        let res = invoke(&c3, "cutoff", json!({}));
        assert_eq!(res["ok"], true);
        assert_eq!(res["data"]["policy"]["level"], "off");
        assert_eq!(res["data"]["listening"], false);
    });

    t1.join().unwrap();
    t2.join().unwrap();
    t3.join().unwrap();
    assert_eq!(invoke(&core, "snapshot", json!({}))["data"]["policy"]["level"], "off");
}

#[test]
fn idle_countdown_field_follows_issue_397_contract_over_ffi() {
    let core = Core::new().unwrap();
    core.set_global_stop_state(GLOBAL_STOP::READY);
    core.set_lifecycle_monitor(LifecycleMonitor::ACTIVE);

    let off = invoke(&core, "snapshot", json!({}));
    assert_eq!(off["ok"], true);
    assert_eq!(off["data"]["lease"]["configuredLevel"], "off");
    assert!(
        off["data"]["lease"].get("idleSecondsRemaining").is_none(),
        "Off 快照不应携带 idleSecondsRemaining：{}",
        off["data"]["lease"]
    );

    let read_only = invoke(&core, "policy_update", json!({"level": "readOnly"}));
    assert_eq!(read_only["ok"], true);
    assert_eq!(read_only["data"]["lease"]["configuredLevel"], "readOnly");
    assert!(
        read_only["data"]["lease"].get("idleSecondsRemaining").is_none(),
        "默认 Read-Only 快照不应携带 idleSecondsRemaining：{}",
        read_only["data"]["lease"]
    );

    let sim_only = invoke(&core, "policy_update", json!({"level": "simOnly"}));
    assert_eq!(sim_only["ok"], true);
    assert_eq!(sim_only["data"]["lease"]["configuredLevel"], "simOnly");
    assert!(
        sim_only["data"]["lease"]
            .get("idleSecondsRemaining")
            .and_then(|v| v.as_f64())
            .is_some_and(|v| v > 0.0),
        "Sim-Only 无租约快照应携带正数 idleSecondsRemaining：{}",
        sim_only["data"]["lease"]
    );

    let back_to_off = invoke(&core, "cutoff", json!({}));
    assert_eq!(back_to_off["ok"], true);
    assert!(
        back_to_off["data"]["lease"].get("idleSecondsRemaining").is_none(),
        "切断回 Off 后快照不应残留 idleSecondsRemaining：{}",
        back_to_off["data"]["lease"]
    );
}
