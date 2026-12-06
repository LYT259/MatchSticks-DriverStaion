//! 生命周期边界监视（ADR-0020）：睡眠 / 熄屏 / 锁屏 / 切换用户 → `ds_core_lifecycle_disable`
//! （失能、中止 Practice、手柄归零、补发失能帧）。
//!
//! 退出（`RunEvent::ExitRequested` / `Exit`）与关窗（`WindowEvent::CloseRequested` / `Destroyed`）在 lib.rs 里接。
//! 平台覆盖（都是系统原生通知，不轮询）：
//!   macOS   NSWorkspace 的 willSleep / screensDidSleep / sessionDidResignActive，loginwindow 的
//!           com.apple.screenIsLocked 分布式通知。另用 userInitiated 活动关闭 App Nap：后台节流会让前端
//!           心跳变慢，看门狗会把「窗口被挡住」误判成「前端卡死」（原生用同一思路的 .latencyCritical）。
//!   Windows 主窗口子类化：WM_POWERBROADCAST(PBT_APMSUSPEND) 睡眠、WM_WTSSESSION_CHANGE 锁屏 / 注销 /
//!           断开。Windows 没有系统级的「熄屏」广播，这一项不覆盖。
//!   Linux   D-Bus：logind PrepareForSleep（系统总线）、login1 Session 的 LockedHint / Active（系统总线）、
//!           org.freedesktop.ScreenSaver 与 org.gnome.ScreenSaver 的 ActiveChanged（会话总线）。
//!           任一条总线连不上就如实上报 lifecycleMonitor = unavailable。login1 的会话信号不区分是不是本会话：
//!           多席位机器上别的会话加锁也会触发失能（方向是从紧的）。
//!
//! 监视器是否真的在工作，经 `ds_core_set_lifecycle_monitor` 写进状态 JSON（`lifecycleMonitor`）。
use crate::ffi::{Core, Lifecycle, LifecycleMonitor};
use std::sync::Arc;

/// 边界动作的落点：生产里是 `ds_core_lifecycle_disable`；测试换成记录器。
pub type Sink = Arc<dyn Fn(i32) + Send + Sync>;
/// 监视器状态的落点（LifecycleMonitor::ACTIVE / UNAVAILABLE）。
pub type MonitorSink = Arc<dyn Fn(i32) + Send + Sync>;

/// 两个落点都绑到 UI 驱动的那个桥接实例。
fn sinks(core: &Core) -> (Sink, MonitorSink) {
    let sink = {
        let core = core.clone_ref();
        Arc::new(move |reason| { core.lifecycle_disable(reason); })
    };
    let monitor = {
        let core = core.clone_ref();
        Arc::new(move |state| { core.set_lifecycle_monitor(state); })
    };
    (sink, monitor)
}

/// 注册平台监视器（在 setup 里、主线程上调用）。
#[cfg(target_os = "macos")]
pub fn install(_app: &tauri::AppHandle, _window: &tauri::WebviewWindow, core: &Core) {
    let (sink, monitor) = sinks(core);
    platform::install_with(sink, monitor);
}

/// 注册平台监视器（在 setup 里、主线程上调用）。
#[cfg(target_os = "windows")]
pub fn install(_app: &tauri::AppHandle, window: &tauri::WebviewWindow, core: &Core) {
    use crate::ffi::LifecycleMonitor;
    let (sink, monitor) = sinks(core);
    // Tauri 返回的是 windows crate 的 newtype HWND(*mut c_void)；桥接层这边用的是裸指针
    match window.hwnd() {
        Ok(hwnd) => platform::install_with(hwnd.0, sink, monitor),
        Err(error) => {
            eprintln!("lifecycle monitor unavailable: no main window handle ({error})");
            monitor(LifecycleMonitor::UNAVAILABLE);
        }
    }
}

/// 注册平台监视器（在 setup 里调用；D-Bus 订阅在各自的线程上）。
#[cfg(target_os = "linux")]
pub fn install(_app: &tauri::AppHandle, _window: &tauri::WebviewWindow, core: &Core) {
    let (sink, monitor) = sinks(core);
    platform::install_with(sink, monitor);
}

/// Windows 消息 → 生命周期原因（纯函数，三平台可测）。None = 不是边界（唤醒、解锁、重新登录都不触发：
/// 醒来不会自动恢复使能，也无需再失能）。
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub fn windows_message_reason(message: u32, wparam: usize) -> Option<i32> {
    const WM_POWERBROADCAST: u32 = 0x218;
    const WM_WTSSESSION_CHANGE: u32 = 0x2B1;
    const PBT_APMSUSPEND: usize = 0x4;
    const WTS_CONSOLE_DISCONNECT: usize = 0x3;
    const WTS_REMOTE_DISCONNECT: usize = 0x4;
    const WTS_SESSION_LOGOFF: usize = 0x6;
    const WTS_SESSION_LOCK: usize = 0x7;
    match (message, wparam) {
        (WM_POWERBROADCAST, PBT_APMSUSPEND) => Some(Lifecycle::SYSTEM_SLEEP),
        (WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK) => Some(Lifecycle::SCREEN_LOCKED),
        (WM_WTSSESSION_CHANGE, WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT | WTS_SESSION_LOGOFF) => Some(Lifecycle::USER_SWITCH),
        _ => None,
    }
}

/// macOS：注册观察者（须在主线程）。测试直接用它换掉落点。
#[cfg(target_os = "macos")]
pub use platform::{install_with, install_with_lock_notification, LOCK_NOTIFICATION};

// MARK: macOS

#[cfg(target_os = "macos")]
mod platform {
    use super::{MonitorSink, Sink, Lifecycle, LifecycleMonitor};
    use std::ffi::{c_char, c_void, CString};
    use std::sync::atomic::{AtomicPtr, Ordering};
    use std::sync::OnceLock;

    type Object = *mut c_void;
    type Selector = *const c_void;
    type CFRef = *const c_void;
    type IOServiceInterestCallback = extern "C" fn(*mut c_void, u32, u32, *mut c_void);

    /// NSActivityUserInitiated（0x00FFFFFF）：对 App Nap 声明「用户发起的延迟敏感活动」，后台不被节流，
    /// 不需要额外授权。
    const NS_ACTIVITY_USER_INITIATED: u64 = 0x00FF_FFFF;
    const K_IO_MESSAGE_CAN_SYSTEM_SLEEP: u32 = 0xE000_0270;
    const K_IO_MESSAGE_SYSTEM_WILL_SLEEP: u32 = 0xE000_0280;

    #[link(name = "AppKit", kind = "framework")]
    extern "C" {}
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRunLoopGetMain() -> CFRef;
        fn CFRunLoopAddSource(run_loop: CFRef, source: CFRef, mode: CFRef);
        static kCFRunLoopDefaultMode: CFRef;
    }
    #[link(name = "IOKit", kind = "framework")]
    extern "C" {
        fn IORegisterForSystemPower(refcon: *mut c_void, the_port_ref: *mut *mut c_void,
                                    callback: IOServiceInterestCallback, notifier: *mut u32) -> u32;
        fn IONotificationPortGetRunLoopSource(port: *mut c_void) -> CFRef;
        fn IOAllowPowerChange(connect: u32, notification_id: i64) -> i32;
    }
    extern "C" {
        fn objc_getClass(name: *const c_char) -> Object;
        fn sel_registerName(name: *const c_char) -> Selector;
        fn objc_msgSend(receiver: Object, selector: Selector) -> i64;
        fn objc_allocateClassPair(superclass: Object, name: *const c_char, extra_bytes: usize) -> Object;
        fn objc_registerClassPair(cls: Object);
        fn class_addMethod(cls: Object, name: Selector, imp: *const c_void, types: *const c_char) -> u8;
        fn class_createInstance(cls: Object, extra_bytes: usize) -> Object;
    }

    static SINK: OnceLock<Sink> = OnceLock::new();
    static APP_NAP_TOKEN: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    static OBSERVER: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

    fn fire(reason: i32) {
        if let Some(sink) = SINK.get() { sink(reason); }
    }

    // 四个通知各配一个方法：方法签名 v@:@
    extern "C" fn workspace_will_sleep(_: Object, _: Selector, _: Object) { fire(Lifecycle::SYSTEM_SLEEP); }
    extern "C" fn screens_did_sleep(_: Object, _: Selector, _: Object) { fire(Lifecycle::DISPLAY_SLEEP); }
    extern "C" fn session_did_resign_active(_: Object, _: Selector, _: Object) { fire(Lifecycle::USER_SWITCH); }
    extern "C" fn screen_is_locked(_: Object, _: Selector, _: Object) { fire(Lifecycle::SCREEN_LOCKED); }

    /// IOKit 的回调里 refcon 是它自己回传的 connect 句柄，不是我们传的指针——只从全局 SINK 取落点。
    extern "C" fn power_callback(refcon: *mut c_void, _service: u32, message_type: u32, argument: *mut c_void) {
        let notification_id = argument as i64;
        match message_type {
            K_IO_MESSAGE_SYSTEM_WILL_SLEEP => {
                fire(Lifecycle::SYSTEM_SLEEP);
                unsafe { IOAllowPowerChange(refcon as u32, notification_id); }
            }
            K_IO_MESSAGE_CAN_SYSTEM_SLEEP => unsafe { IOAllowPowerChange(refcon as u32, notification_id); },
            _ => {}
        }
    }

    fn cstr(text: &str) -> *const c_char {
        Box::leak(CString::new(text).expect("Objective-C string without NUL").into_boxed_c_str()).as_ptr()
    }

    unsafe fn class(name: &str) -> Object { objc_getClass(cstr(name)) }
    unsafe fn selector(name: &str) -> Selector { sel_registerName(cstr(name)) }

    unsafe fn send0(receiver: Object, selector: Selector) -> Object {
        let function: unsafe extern "C" fn(Object, Selector) -> Object = std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector)
    }

    /// `stringWithUTF8String:`（第一个参数是 C 字符串）
    unsafe fn send_cstring(receiver: Object, selector: Selector, argument: *const c_char) -> Object {
        let function: unsafe extern "C" fn(Object, Selector, *const c_char) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, argument)
    }

    /// `addObserver:selector:name:object:`（四个参数一个都不能少：object 传 nil）
    unsafe fn add_observer(center: Object, action: Selector, observer: Object, notification: Object) {
        let function: unsafe extern "C" fn(Object, Selector, Object, Selector, Object, Object) =
            std::mem::transmute(objc_msgSend as *const ());
        function(center, selector("addObserver:selector:name:object:"), observer, action, notification, std::ptr::null_mut());
    }

    /// `beginActivityWithOptions:reason:`（NS_OPTIONS 是 NSUInteger）
    unsafe fn begin_activity(receiver: Object, selector: Selector, options: u64, reason: Object) -> Object {
        let function: unsafe extern "C" fn(Object, Selector, u64, Object) -> Object =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, options, reason)
    }

    /// 关闭 App Nap（与原生 DSModel.start() 同目的）。活动对象留在进程生命周期内。
    pub fn disable_app_nap() {
        unsafe {
            let reason = send_cstring(class("NSString"), selector("stringWithUTF8String:"), cstr("MatchSticks Driver Station control loop and UI heartbeat watchdog"));
            let token = begin_activity(send0(class("NSProcessInfo"), selector("processInfo")),
                                       selector("beginActivityWithOptions:reason:"), NS_ACTIVITY_USER_INITIATED, reason);
            APP_NAP_TOKEN.store(token, Ordering::Relaxed);
        }
    }

    /// 动态注册一个只带四个通知方法的类（Rust 侧只有函数，没有可用于 block 回调的对象）。
    unsafe fn make_observer() -> Object {
        let class_name = CString::new("MdsLifecycleObserver").expect("static class name");
        let existing = objc_getClass(class_name.as_ptr());
        let class = if existing.is_null() {
            let class = objc_allocateClassPair(class("NSObject"), class_name.as_ptr(), 0);
            assert!(!class.is_null(), "objc_allocateClassPair failed");
            let types = b"v@:@\0".as_ptr() as *const c_char;
            let methods: [(Selector, *const c_void); 4] = [
                (selector("mdsWorkspaceWillSleep:"), workspace_will_sleep as *const c_void),
                (selector("mdsScreensDidSleep:"), screens_did_sleep as *const c_void),
                (selector("mdsSessionDidResignActive:"), session_did_resign_active as *const c_void),
                (selector("mdsScreenIsLocked:"), screen_is_locked as *const c_void),
            ];
            for (name, implementation) in methods {
                assert_ne!(class_addMethod(class, name, implementation, types), 0, "class_addMethod failed");
            }
            objc_registerClassPair(class);
            class
        } else {
            existing
        };
        let observer = class_createInstance(class, 0);
        assert!(!observer.is_null(), "class_createInstance failed");
        // 通知中心不 retain 观察者：class_createInstance 返回的是 +1 的对象，这里再存进进程级静态量保活
        OBSERVER.store(observer, Ordering::Relaxed);
        observer
    }

    /// loginwindow 锁屏时发出的分布式通知名。
    pub const LOCK_NOTIFICATION: &str = "com.apple.screenIsLocked";

    /// 注册观察者（须在主线程：setup 里调用）。重复调用是空操作。
    pub fn install_with(sink: Sink, monitor: MonitorSink) {
        install_with_lock_notification(sink, monitor, LOCK_NOTIFICATION);
    }

    /// 同上，但锁屏通知名可换：测试用私有名字，不向整个登录会话广播伪造的锁屏通知
    /// （密码管理器之类也会监听 com.apple.screenIsLocked）。
    #[doc(hidden)]
    pub fn install_with_lock_notification(sink: Sink, monitor: MonitorSink, lock_notification: &'static str) {
        if SINK.set(sink).is_err() {
            return;
        }
        disable_app_nap();
        unsafe {
            let observer = make_observer();
            let workspace = send0(class("NSWorkspace"), selector("sharedWorkspace"));
            let workspace_center = send0(workspace, selector("notificationCenter"));
            let distributed = send0(class("NSDistributedNotificationCenter"), selector("defaultCenter"));
            for (center, name, action) in [
                (workspace_center, "NSWorkspaceWillSleepNotification", "mdsWorkspaceWillSleep:"),
                (workspace_center, "NSWorkspaceScreensDidSleepNotification", "mdsScreensDidSleep:"),
                (workspace_center, "NSWorkspaceSessionDidResignActiveNotification", "mdsSessionDidResignActive:"),
                (distributed, lock_notification, "mdsScreenIsLocked:"),
            ] {
                let notification = send_cstring(class("NSString"), selector("stringWithUTF8String:"), cstr(name));
                add_observer(center, selector(action), observer, notification);
            }
            // 系统睡眠（IOKit）：回调要经主运行循环的源投递
            let mut port: *mut c_void = std::ptr::null_mut();
            let mut notifier: u32 = 0;
            let registered = IORegisterForSystemPower(std::ptr::null_mut(), &mut port, power_callback, &mut notifier) != 0;
            let source = if registered { IONotificationPortGetRunLoopSource(port) } else { std::ptr::null() };
            if !source.is_null() {
                CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
            }
            let active = registered && !source.is_null() && !workspace_center.is_null() && !distributed.is_null();
            monitor(if active { LifecycleMonitor::ACTIVE } else { LifecycleMonitor::UNAVAILABLE });
            if !active {
                eprintln!("lifecycle monitor unavailable: iokit={registered} workspace_center={} distributed={}",
                          !workspace_center.is_null(), !distributed.is_null());
            }
        }
    }
}

// MARK: Windows

#[cfg(target_os = "windows")]
mod platform {
    use super::{windows_message_reason, MonitorSink, Sink, LifecycleMonitor};
    use std::sync::OnceLock;
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
    use windows_sys::Win32::System::RemoteDesktop::{NOTIFY_FOR_THIS_SESSION, WTSRegisterSessionNotification};
    use windows_sys::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};

    static SINK: OnceLock<Sink> = OnceLock::new();

    unsafe extern "system" fn subclass_proc(hwnd: HWND, message: u32, wparam: WPARAM, lparam: LPARAM,
                                            _id: usize, _data: usize) -> LRESULT {
        if let Some(reason) = windows_message_reason(message, wparam) {
            if let Some(sink) = SINK.get() { sink(reason); }
        }
        DefSubclassProc(hwnd, message, wparam, lparam)
    }

    /// 子类化必须在窗口所属线程（主线程）上做；setup 就在主线程。
    pub fn install_with(hwnd: HWND, sink: Sink, monitor: MonitorSink) {
        if SINK.set(sink).is_err() {
            return;
        }
        let state = if hwnd.is_null() {
            (false, false)
        } else {
            unsafe {
                let subclassed = SetWindowSubclass(hwnd, Some(subclass_proc), SUBCLASS_ID, 0) != 0;
                let session = WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION) != 0;
                (subclassed, session)
            }
        };
        let active = state.0; // 睡眠靠 WM_POWERBROADCAST（子类化）；会话通知是锁屏 / 切用户的补充
        monitor(if active { LifecycleMonitor::ACTIVE } else { LifecycleMonitor::UNAVAILABLE });
        if !active || !state.1 {
            eprintln!("lifecycle monitor: subclassed={} session_notification={}", state.0, state.1);
        }
    }

    const SUBCLASS_ID: usize = 0x4D44_5301;
}

// MARK: Linux

#[cfg(target_os = "linux")]
mod platform {
    use super::{MonitorSink, Sink, Lifecycle, LifecycleMonitor};
    use std::collections::HashMap;
    use std::future::poll_fn;
    use std::pin::Pin;
    use std::sync::OnceLock;
    use std::time::Duration;
    use zbus::message::Message;
    use zbus::{Connection, MessageStream};
    use futures_core::Stream;

    static SINK: OnceLock<Sink> = OnceLock::new();

    /// login1 会话属性变化 → 边界原因。LockedHint = 锁屏；Active 变 false = 会话不再是活动会话（切换用户）。
    pub fn login1_property_reason(changed: &HashMap<String, zbus::zvariant::Value>) -> Option<i32> {
        if let Some(true) = changed.get("LockedHint").and_then(|value| bool::try_from(value.clone()).ok()) {
            return Some(Lifecycle::SCREEN_LOCKED);
        }
        if let Some(false) = changed.get("Active").and_then(|value| bool::try_from(value.clone()).ok()) {
            return Some(Lifecycle::USER_SWITCH);
        }
        None
    }

    pub fn install_with(sink: Sink, monitor: MonitorSink) {
        if SINK.set(sink).is_err() {
            return;
        }
        std::thread::Builder::new()
            .name("ds-lifecycle".into())
            .spawn(move || {
                let mut watchers = Vec::new();
                for (bus, rule, handler) in [
                    (Bus::System, "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'", handle_prepare_for_sleep as Handler),
                    (Bus::System, "type='signal',interface='org.freedesktop.login1.Session',member='PropertiesChanged'", handle_session_properties as Handler),
                    (Bus::Session, "type='signal',interface='org.freedesktop.ScreenSaver',member='ActiveChanged'", handle_active_changed as Handler),
                    (Bus::Session, "type='signal',interface='org.gnome.ScreenSaver',member='ActiveChanged'", handle_active_changed as Handler),
                ] {
                    match watch(bus, rule, handler) {
                        Ok(watcher) => watchers.push(watcher),
                        Err(error) => eprintln!("lifecycle watcher {rule}: {error}"),
                    }
                }
                // 任一条规则没订阅上，对应的边界就没人报：整体按不可用上报，不假装覆盖完整
                let active = watchers.len() == 4;
                monitor(if active { LifecycleMonitor::ACTIVE } else { LifecycleMonitor::UNAVAILABLE });
                for (index, watcher) in watchers.into_iter().enumerate() {
                    let _ = watcher.join();
                    // 任何一个订阅结束，覆盖就已经不完整：立刻按不可用上报，不等其余的也结束
                    if index == 0 {
                        monitor(LifecycleMonitor::UNAVAILABLE);
                    }
                }
            })
            .ok();
    }

    type Handler = fn(&Message) -> Option<i32>;

    /// PrepareForSleep(true) = 即将睡眠；false = 已唤醒，不触发。
    fn handle_prepare_for_sleep(message: &Message) -> Option<i32> {
        match message.body().deserialize::<(bool,)>() {
            Ok((true,)) => Some(Lifecycle::SYSTEM_SLEEP),
            _ => None,
        }
    }

    fn handle_session_properties(message: &Message) -> Option<i32> {
        // body() 按值返回：先绑定到局部变量，反序列化出的 Value 才有地方借
        let body = message.body();
        let (_, changed, _): (String, HashMap<String, zbus::zvariant::Value>, Vec<String>) =
            body.deserialize().ok()?;
        login1_property_reason(&changed)
    }

    /// 屏保 / 锁屏界面 ActiveChanged(true)；解除不触发。
    fn handle_active_changed(message: &Message) -> Option<i32> {
        match message.body().deserialize::<(bool,)>() {
            Ok((true,)) => Some(Lifecycle::SCREEN_LOCKED),
            _ => None,
        }
    }

    #[derive(Clone, Copy)]
    enum Bus {
        System,
        Session,
    }

    /// 在自己的线程上订阅一条信号规则；订阅成功后返回线程句柄，连不上立即返回 Err。
    fn watch(bus: Bus, rule: &'static str, handler: Handler) -> Result<std::thread::JoinHandle<()>, String> {
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
        let thread = std::thread::Builder::new()
            .name("ds-lifecycle-watch".into())
            .spawn(move || {
                let started = zbus::block_on(async {
                    let connection = match bus {
                        Bus::System => Connection::system().await,
                        Bus::Session => Connection::session().await,
                    }
                    .map_err(|error| error.to_string())?;
                    let rule: zbus::OwnedMatchRule = rule.try_into().map_err(|error| zbus::Error::from(error).to_string())?;
                    let stream = MessageStream::for_match_rule(rule, &connection, Some(16))
                        .await
                        .map_err(|error| error.to_string())?;
                    Ok::<_, String>((connection, stream))
                });
                // 连接要一直活着： drops 掉就等于断开订阅
                let (_connection, mut stream) = match started {
                    Ok(pair) => {
                        let _ = ready_tx.send(Ok(()));
                        pair
                    }
                    Err(error) => {
                        let _ = ready_tx.send(Err(error));
                        return;
                    }
                };
                let outcome = zbus::block_on(async {
                    loop {
                        let next = poll_fn(|context| Pin::new(&mut stream).poll_next(context)).await;
                        match next {
                            Some(Ok(message)) => {
                                if let (Some(sink), Some(reason)) = (SINK.get(), handler(&message)) {
                                    sink(reason);
                                }
                            }
                            Some(Err(error)) => return Err(error.to_string()),
                            None => return Ok(()),
                        }
                    }
                });
                if let Err(error) = outcome {
                    eprintln!("lifecycle watcher {rule} ended: {error}");
                }
            })
            .map_err(|error| error.to_string())?;
        match ready_rx.recv_timeout(Duration::from_secs(10)) {
            Ok(Ok(())) => Ok(thread),
            Ok(Err(error)) => Err(error),
            Err(error) => Err(format!("watcher {rule} did not start: {error}")),
        }
    }
}
