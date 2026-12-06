//! macOS 生命周期观察者的端到端用例（ADR-0021），自带 main 而不用 libtest。
//!
//! 原因：NSWorkspace / 分布式通知中心的观察者必须注册在主线程、主运行循环必须在转——这正是 Tauri 应用里
//! `lifecycle::install` 在 setup（主线程）被调用的情形；libtest 把用例放在工作线程上，分布式通知不会投递。
//! 锁屏通知用私有名字，不向登录会话广播伪造的 com.apple.screenIsLocked（密码管理器之类也在监听它）。
//!
//! 运行：cargo test --test lifecycle_macos

// 只在 macOS 上引用 Objective-C / CoreFoundation 的符号：其余平台这个用例照样编译、链接，直接打印 skipped 后退出。
fn main() {
    if !cfg!(target_os = "macos") {
        println!("lifecycle_macos: skipped (not macOS)");
        return;
    }
    #[cfg(target_os = "macos")]
    macos::run();
}

#[cfg(target_os = "macos")]
mod macos {
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use matchsticks_driver_station_lib::ffi::{Lifecycle, LifecycleMonitor};


    type Object = *mut std::ffi::c_void;
    type Selector = *const std::ffi::c_void;

    unsafe extern "C" {
        fn objc_getClass(name: *const std::ffi::c_char) -> Object;
        fn sel_registerName(name: *const std::ffi::c_char) -> Selector;
        fn objc_msgSend() -> Object;
        fn CFRunLoopRunInMode(mode: Object, seconds: f64, return_after_source_handled: u8) -> i32;
        static kCFRunLoopDefaultMode: Object;
    }

    fn cstring(text: &str) -> *const std::ffi::c_char {
        std::ffi::CString::new(text).expect("no NUL").into_raw()
    }

    unsafe fn send0(receiver: Object, selector: Selector) -> Object {
        let function: unsafe extern "C" fn(Object, Selector) -> Object = std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector)
    }

    unsafe fn nsstring(text: &str) -> Object {
        let function: unsafe extern "C" fn(Object, Selector, *const std::ffi::c_char) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(objc_getClass(cstring("NSString")), sel_registerName(cstring("stringWithUTF8String:")), cstring(text))
    }

    /// postNotificationName:object:（object 传 nil；每个参数都要占位，否则寄存器残值会被当对象 retain）
    unsafe fn post(center: Object, name: Object) {
        let function: unsafe extern "C" fn(Object, Selector, Object, Object) = std::mem::transmute(objc_msgSend as *const ());
        function(center, sel_registerName(cstring("postNotificationName:object:")), name, std::ptr::null_mut());
    }

    /// postNotificationName:object:userInfo:deliverImmediately:
    unsafe fn post_distributed(center: Object, name: Object) {
        let function: unsafe extern "C" fn(Object, Selector, Object, Object, Object, u8) =
            std::mem::transmute(objc_msgSend as *const ());
        function(center, sel_registerName(cstring("postNotificationName:object:userInfo:deliverImmediately:")),
                 name, std::ptr::null_mut(), std::ptr::null_mut(), 1);
    }

    pub fn run() {
        let mut failures = 0usize;
        let mut checks = 0usize;
        let mut check = |ok: bool, label: String| {
            checks += 1;
            println!("  {} {label}", if ok { "PASS" } else { "FAIL" });
            if !ok { failures += 1; }
        };

        let fired: Arc<Mutex<Vec<i32>>> = Arc::new(Mutex::new(Vec::new()));
        let sink = {
            let fired = fired.clone();
            Arc::new(move |reason: i32| fired.lock().expect("fired").push(reason))
        };
        let monitor_state = Arc::new(Mutex::new(None::<i32>));
        let monitor = {
            let state = monitor_state.clone();
            Arc::new(move |value: i32| *state.lock().expect("monitor state") = Some(value))
        };
        // 电源确认的记录器：测试不向 IOKit 确认任何电源变更（本机不会真的睡眠）
        let acks: Arc<Mutex<Vec<(u32, i64)>>> = Arc::new(Mutex::new(Vec::new()));
        let ack = {
            let acks = acks.clone();
            Arc::new(move |connect: u32, notification_id: i64| acks.lock().expect("acks").push((connect, notification_id)))
        };
        // 私有的锁屏通知名：不向登录会话广播伪造的 com.apple.screenIsLocked
        let lock_notification: &'static str =
            Box::leak(format!("org.matchsticks-driver-station.test.screenIsLocked.{}", std::process::id()).into_boxed_str());
        matchsticks_driver_station_lib::lifecycle::install_with_lock_notification_and_ack(sink, monitor, lock_notification, Some(ack));
        let active = *monitor_state.lock().expect("monitor state") == Some(LifecycleMonitor::ACTIVE);
        check(active, "macOS 上生命周期监视器可用（IOKit + NSWorkspace + 分布式通知都已注册）".to_string());

        let (workspace_center, distributed) = unsafe {
            let workspace = send0(objc_getClass(cstring("NSWorkspace")), sel_registerName(cstring("sharedWorkspace")));
            let workspace_center = send0(workspace, sel_registerName(cstring("notificationCenter")));
            let distributed = send0(objc_getClass(cstring("NSDistributedNotificationCenter")), sel_registerName(cstring("defaultCenter")));
            (workspace_center, distributed)
        };

        // NSWorkspace 通知中心是进程内的：postNotification 同步投递到观察者
        for name in ["NSWorkspaceWillSleepNotification", "NSWorkspaceScreensDidSleepNotification",
                     "NSWorkspaceSessionDidResignActiveNotification"] {
            unsafe { post(workspace_center, nsstring(name)) };
        }
        let reasons = fired.lock().expect("fired").clone();
        check(reasons.contains(&Lifecycle::SYSTEM_SLEEP), format!("willSleep → systemSleep（实际 {reasons:?}）"));
        check(reasons.contains(&Lifecycle::DISPLAY_SLEEP), format!("screensDidSleep → displaySleep（实际 {reasons:?}）"));
        check(reasons.contains(&Lifecycle::USER_SWITCH), format!("sessionDidResignActive → userSwitch（实际 {reasons:?}）"));
        check(reasons.len() == 3, format!("每条通知恰好一次：{reasons:?}"));

        // 锁屏通知走分布式通知中心：post 之后要转主运行循环才投递
        unsafe { post_distributed(distributed, nsstring(lock_notification)) };
        let started = Instant::now();
        while !fired.lock().expect("fired").contains(&Lifecycle::SCREEN_LOCKED) && started.elapsed() < Duration::from_secs(5) {
            unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, 0) };
        }
        let reasons = fired.lock().expect("fired").clone();
        check(reasons.contains(&Lifecycle::SCREEN_LOCKED), format!("分布式锁屏通知 → screenLocked（实际 {reasons:?}）"));

        // IOKit 系统睡眠：按 IOKit 调用回调的方式投递（refcon = 注册时传入的 null），不真的睡眠
        use matchsticks_driver_station_lib::lifecycle::{
            simulate_power_message, power_connect, IO_MESSAGE_CAN_SYSTEM_SLEEP, IO_MESSAGE_SYSTEM_WILL_SLEEP,
        };
        let connect = power_connect();
        check(connect != 0, format!("IORegisterForSystemPower 返回的 io_connect_t 已保存且非 0（实际 {connect}）"));
        let before = fired.lock().expect("fired").len();
        simulate_power_message(IO_MESSAGE_SYSTEM_WILL_SLEEP, 0x1234);
        let reasons = fired.lock().expect("fired").clone();
        check(reasons.len() == before + 1 && reasons.last() == Some(&Lifecycle::SYSTEM_SLEEP),
              format!("kIOMessageSystemWillSleep → systemSleep（实际 {reasons:?}）"));
        let acks_now = acks.lock().expect("acks").clone();
        check(acks_now.last() == Some(&(connect, 0x1234)),
              format!("SystemWillSleep 用保存的 io_connect_t 确认电源变更（实际 {:?}，保存的句柄 {connect}）", acks_now.last()));
        check(acks_now.iter().all(|(used, _)| *used == connect && *used != 0),
              "任何确认都不得用 refcon（注册时传的是 null → 0）：句柄为 0 的确认无效，系统会等到超时".to_string());
        simulate_power_message(IO_MESSAGE_CAN_SYSTEM_SLEEP, 0x5678);
        // 先取快再比对：同一条语句里锁两次会把自己锁死
        let last_ack = acks.lock().expect("acks").last().copied();
        check(last_ack == Some((connect, 0x5678)),
              format!("kIOMessageCanSystemSleep 同样用保存的 io_connect_t 确认（实际 {last_ack:?}）"));
        let fired_count = fired.lock().expect("fired").len();
        check(fired_count == before + 1, "空闲睡眠请求（CanSystemSleep）不触发失能".to_string());
        let acked = acks.lock().expect("acks").len();
        simulate_power_message(0xE000_0300, 0x9);
        let acked_after = acks.lock().expect("acks").len();
        check(acked_after == acked, "其他电源消息不确认".to_string());

        println!("lifecycle_macos: {} ({checks} checks, {failures} failures)",
                 if failures == 0 { "ALL PASS" } else { "FAILED" });
        std::process::exit(if failures == 0 { 0 } else { 1 });
    }
}
