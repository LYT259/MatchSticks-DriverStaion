//! 生命周期边界监视（ADR-0021）：睡眠 / 熄屏 / 锁屏 / 切换用户 → `ds_core_lifecycle_disable`
//! （失能、中止 Practice、手柄归零、补发失能帧）。
//!
//! 退出（`RunEvent::ExitRequested` / `Exit`）与关窗（`WindowEvent::CloseRequested` / `Destroyed`）在 lib.rs 里接。
//! 平台覆盖（都是系统原生通知，不轮询）：
//!   macOS   NSWorkspace 的 willSleep / screensDidSleep / sessionDidResignActive，loginwindow 的
//!           com.apple.screenIsLocked 分布式通知。另用 userInitiatedAllowingIdleSystemSleep | latencyCritical
//!           活动关闭 App Nap（与原生 DSModel.controlLoopActivityOptions 同口径）：后台节流会让前端
//!           心跳变慢，看门狗会把「窗口被挡住」误判成「前端卡死」。
//!   Windows 主窗口子类化：WM_POWERBROADCAST(PBT_APMSUSPEND) 睡眠、WM_WTSSESSION_CHANGE 锁屏 / 注销 /
//!           断开。Windows 没有系统级的「熄屏」广播，这一项不覆盖。
//!   Linux   D-Bus：logind PrepareForSleep（系统总线）、login1 Session 的 LockedHint / Active（系统总线）、
//!           org.freedesktop.ScreenSaver 与 org.gnome.ScreenSaver 的 ActiveChanged（会话总线）。
//!           系统总线上没有 logind 的主人、或任一条总线连不上，都如实上报 lifecycleMonitor = unavailable。
//!           login1 的会话信号不区分是不是本会话：多席位机器上别的会话加锁也会触发失能（方向是从紧的）。
//!
//! 监视器是否真的在工作，经 `ds_core_set_lifecycle_monitor` 写进状态 JSON（`lifecycleMonitor`）。
use crate::ffi::{Core, Lifecycle, LifecycleMonitor};
use std::sync::{Arc, Mutex};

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

/// Windows 上监视器是否可用（纯函数，三平台可测）。`subclassed` = 主窗口子类化成功（睡眠靠它收 WM_POWERBROADCAST）；
/// `session_notification` = `WTSRegisterSessionNotification` 成功（锁屏 / 切用户靠它）。两路缺一不可：缺哪一路，
/// 哪一路的边界就没人报，与 Linux「任一订阅线程失活即不可用」同口径。
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub fn windows_monitor_state(subclassed: bool, session_notification: bool) -> i32 {
    if subclassed && session_notification { LifecycleMonitor::ACTIVE } else { LifecycleMonitor::UNAVAILABLE }
}

/// login1（systemd-logind）在系统总线上的知名名。
pub const LOGIN1_NAME: &str = "org.freedesktop.login1";
/// login1 的会话对象接口。
pub const LOGIN1_SESSION_INTERFACE: &str = "org.freedesktop.login1.Session";

/// 订阅 login1 会话属性变化（LockedHint / Active）的 D-Bus 匹配规则。
///
/// 按 D-Bus 规范，属性变更信号 `PropertiesChanged` 发在标准接口 `org.freedesktop.DBus.Properties` 上，被改的接口名
/// 在消息体首参（`arg0`）。写成 `interface='org.freedesktop.login1.Session',member='PropertiesChanged'` 语法合法、
/// AddMatch 也成功，但总线上永远没有匹配它的信号：锁屏与切换用户一条都收不到，监视器却报「已启用」（Issue #173）。
/// 发信方限定为 logind：这个信号谁都能发，只认它的那一份。
pub const LOGIN1_SESSION_PROPERTIES_RULE: &str = "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.freedesktop.login1.Session'";

/// 一条 login1 会话 `PropertiesChanged` 里本模块关心的两个属性；None = 这条信号没带它。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Login1SessionChanges {
    /// LockedHint：会话是否被锁
    pub locked_hint: Option<bool>,
    /// Active：会话是否仍是活动会话
    pub active: Option<bool>,
}

/// login1 会话属性变化 → 边界原因（纯函数，三平台可测）。`iface` 是消息体首参，也就是被改的接口名：不是
/// `org.freedesktop.login1.Session` 的一律不算（匹配规则已按 arg0 筛过，这里是第二道）。
/// LockedHint 变 true → 锁屏；Active 变 false → 会话不再是活动会话（切换用户）。解锁与回到本会话不触发。
pub fn login1_property_reason(iface: &str, changes: Login1SessionChanges) -> Option<i32> {
    if iface != LOGIN1_SESSION_INTERFACE {
        return None;
    }
    if changes.locked_hint == Some(true) {
        return Some(Lifecycle::SCREEN_LOCKED);
    }
    if changes.active == Some(false) {
        return Some(Lifecycle::USER_SWITCH);
    }
    None
}

/// 一组订阅线程的失活账本（Linux 的 D-Bus 监视用；逻辑本身三平台可测）。
///
/// 每个订阅线程各持一个退出守卫（`guard`）：线程以任何方式结束——正常返回、出错返回、panic 展开——都算失活。
/// 覆盖是否完整只看账本，不看 `join` 的先后：先结束的线程自己上报，不等排在它前面的线程。
#[derive(Clone)]
pub struct WatcherLedger {
    shared: Arc<LedgerShared>,
}

struct LedgerShared {
    monitor: MonitorSink,
    state: Mutex<LedgerState>,
}

#[derive(Default)]
struct LedgerState {
    /// 已退出的订阅线程（按序号置位）
    exited: u32,
    /// 不可用已经报过了
    unavailable_reported: bool,
}

impl WatcherLedger {
    pub fn new(monitor: MonitorSink) -> Self {
        Self { shared: Arc::new(LedgerShared { monitor, state: Mutex::new(LedgerState::default()) }) }
    }

    /// 序号为 `index` 的订阅线程的退出守卫。
    pub fn guard(&self, index: u8) -> WatcherGuard {
        WatcherGuard { ledger: Some(self.clone()), index }
    }

    /// 某个订阅线程退出了：立刻上报不可用，第一个退出的线程报，其余不重复。返回是否由这次调用上报。
    fn exit(&self, index: u8) -> bool {
        // 上报放在锁里：「可用」只在有线程退出之前才发，两者必须排好序——否则先到的「不可用」会被后到的「可用」盖掉。
        let mut state = self.shared.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        // 账本按 32 个线程设计；序号更大的折叠到低位，只影响「是哪一条」，不影响「有线程退出」这个事实
        state.exited |= 1u32 << (index & 31);
        self.publish_unavailable_locked(&mut state)
    }

    /// 启动期已经知道覆盖不完整时也走同一标志，避免之后 watcher 退出再报一次。
    pub fn publish_unavailable(&self) -> bool {
        let mut state = self.shared.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        self.publish_unavailable_locked(&mut state)
    }

    fn publish_unavailable_locked(&self, state: &mut LedgerState) -> bool {
        if state.unavailable_reported {
            return false;
        }
        state.unavailable_reported = true;
        (self.shared.monitor)(LifecycleMonitor::UNAVAILABLE);
        true
    }

    /// 是否所有订阅线程都还在。
    pub fn is_intact(&self) -> bool {
        self.shared.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).exited == 0
    }

    /// 订阅都起来之后调用：所有线程都还在才上报可用，返回是否上报了。已经有线程退出时不上报——
    /// 它自己已经报过不可用，这里不能再把监视器说成可用。
    pub fn publish_active(&self) -> bool {
        let state = self.shared.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if state.exited != 0 {
            return false;
        }
        (self.shared.monitor)(LifecycleMonitor::ACTIVE);
        true
    }
}

/// 订阅线程的退出守卫：线程结束时随栈展开落到 Drop。
pub struct WatcherGuard {
    ledger: Option<WatcherLedger>,
    index: u8,
}

impl Drop for WatcherGuard {
    fn drop(&mut self) {
        if let Some(ledger) = self.ledger.take() {
            ledger.exit(self.index);
        }
    }
}

/// macOS `NSActivityOptions` 位掩码（`Foundation/NSProcessInfo.h`）：
/// 组合 `NSActivityUserInitiatedAllowingIdleSystemSleep` 与 `NSActivityLatencyCritical`，
/// 与原生 `DSModel.controlLoopActivityOptions` 完全一致——防 App Nap / 后台降权与定时器合并，同时不阻止正常空闲睡眠。
pub const NS_ACTIVITY_IDLE_SYSTEM_SLEEP_DISABLED: u64 = 1u64 << 20;
pub const NS_ACTIVITY_USER_INITIATED: u64 = 0x00FF_FFFF;
pub const NS_ACTIVITY_USER_INITIATED_ALLOWING_IDLE_SYSTEM_SLEEP: u64 =
    NS_ACTIVITY_USER_INITIATED & !NS_ACTIVITY_IDLE_SYSTEM_SLEEP_DISABLED;
pub const NS_ACTIVITY_LATENCY_CRITICAL: u64 = 0xFF_0000_0000;
pub const MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS: u64 =
    NS_ACTIVITY_USER_INITIATED_ALLOWING_IDLE_SYSTEM_SLEEP | NS_ACTIVITY_LATENCY_CRITICAL;

/// macOS：注册观察者（须在主线程）。测试直接用它换掉落点。
#[cfg(target_os = "macos")]
pub use platform::{
    app_nap_token, disable_app_nap, end_app_nap, install_with, install_with_lock_notification,
    install_with_lock_notification_and_ack, power_connect, power_run_loop_source, simulate_power_message,
    AppNapActivity, IO_MESSAGE_CAN_SYSTEM_SLEEP, IO_MESSAGE_SYSTEM_WILL_SLEEP, LOCK_NOTIFICATION,
};

#[cfg(not(target_os = "macos"))]
pub fn end_app_nap() {}

/// 电源确认（macOS 上是 IOKit 的 `IOAllowPowerChange(connect, notification_id)`）的落点：生产里是 IOKit；
/// 测试换成记录器，不真的确认任何电源变更。
#[cfg(target_os = "macos")]
pub type AckSink = Arc<dyn Fn(u32, i64) + Send + Sync>;

/// Linux：注册 D-Bus 监视。测试直接用它换掉落点，并在测试自己起的私有总线上冒充 logind 发信号
/// （tests/lifecycle_linux.rs）；`handle_session_properties` 用来单独验处理器自己的接口名过滤。
#[cfg(target_os = "linux")]
#[doc(hidden)]
pub use platform::{handle_session_properties, install_with};

// MARK: macOS

#[cfg(target_os = "macos")]
mod platform {
    use super::{AckSink, MonitorSink, Sink, Lifecycle, LifecycleMonitor};
    use std::ffi::{c_char, c_void, CString};
    use std::sync::atomic::{AtomicPtr, AtomicU32, Ordering};
    use std::sync::OnceLock;

    type Object = *mut c_void;
    type Selector = *const c_void;
    type CFRef = *const c_void;
    type IOServiceInterestCallback = extern "C" fn(*mut c_void, u32, u32, *mut c_void);

    /// kIOMessageCanSystemSleep：系统想空闲睡眠，允许即可
    pub const IO_MESSAGE_CAN_SYSTEM_SLEEP: u32 = 0xE000_0270;
    /// kIOMessageSystemWillSleep：系统马上睡眠，必须确认，否则等到超时
    pub const IO_MESSAGE_SYSTEM_WILL_SLEEP: u32 = 0xE000_0280;

    #[link(name = "AppKit", kind = "framework")]
    extern "C" {}
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRunLoopGetMain() -> CFRef;
        fn CFRunLoopAddSource(run_loop: CFRef, source: CFRef, mode: CFRef);
        static kCFRunLoopCommonModes: CFRef;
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
        fn objc_retain(obj: Object) -> Object;
        fn objc_release(obj: Object);
        fn objc_autoreleasePoolPush() -> *mut c_void;
        fn objc_autoreleasePoolPop(pool: *mut c_void);
    }

    static SINK: OnceLock<Sink> = OnceLock::new();
    static APP_NAP_TOKEN: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    static OBSERVER: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    /// `IORegisterForSystemPower` 的返回值，也是确认电源变更（`IOAllowPowerChange`）要用的句柄；0 = 没注册上。
    /// 回调的 refcon 是注册时传入的 null，与它无关：确认时读这里。
    static POWER_CONNECT: AtomicU32 = AtomicU32::new(0);
    /// 注册得到的端口、RunLoop 源与通知句柄：进程生命周期内一直持有，不丢
    static POWER_PORT: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    static POWER_SOURCE: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    static POWER_NOTIFIER: AtomicU32 = AtomicU32::new(0);
    /// 电源确认的落点：测试换成记录器；生产为空 = 直接调 IOKit
    static ACK: OnceLock<AckSink> = OnceLock::new();

    fn fire(reason: i32) {
        if let Some(sink) = SINK.get() { sink(reason); }
    }

    // 四个通知各配一个方法：方法签名 v@:@
    extern "C" fn workspace_will_sleep(_: Object, _: Selector, _: Object) { fire(Lifecycle::SYSTEM_SLEEP); }
    extern "C" fn screens_did_sleep(_: Object, _: Selector, _: Object) { fire(Lifecycle::DISPLAY_SLEEP); }
    extern "C" fn session_did_resign_active(_: Object, _: Selector, _: Object) { fire(Lifecycle::USER_SWITCH); }
    extern "C" fn screen_is_locked(_: Object, _: Selector, _: Object) { fire(Lifecycle::SCREEN_LOCKED); }

    /// 确认电源变更。生产里是 IOKit 的 `IOAllowPowerChange`；测试换成记录器。
    fn ack(connect: u32, notification_id: i64) {
        if let Some(ack) = ACK.get() {
            ack(connect, notification_id);
            return;
        }
        unsafe { IOAllowPowerChange(connect, notification_id) };
    }

    /// IOKit 的电源通知回调。第一个参数是注册时原样传回的 refcon（这里是 null），**不是**连接句柄：拿它去确认
    /// 永远无效，系统等不到确认只能在超时后才睡。确认必须用自己保存的 io_connect_t（`POWER_CONNECT`）。
    /// 通知号直接放在 `argument` 指针位里（IOPMLib.h：`(long)messageArgument`），不是指向它的指针。
    extern "C" fn power_callback(_refcon: *mut c_void, _service: u32, message_type: u32, argument: *mut c_void) {
        let notification_id = argument as i64;
        let connect = POWER_CONNECT.load(Ordering::Relaxed);
        match message_type {
            IO_MESSAGE_SYSTEM_WILL_SLEEP => {
                fire(Lifecycle::SYSTEM_SLEEP);
                acknowledge(connect, notification_id);
            }
            IO_MESSAGE_CAN_SYSTEM_SLEEP => acknowledge(connect, notification_id),
            _ => {}
        }
    }

    /// 用保存的 io_connect_t 确认电源变更。没注册上（句柄为 0）时无从确认：不拿 0 去调 IOKit。
    fn acknowledge(connect: u32, notification_id: i64) {
        if connect == 0 {
            eprintln!("lifecycle: power change {notification_id} cannot be acknowledged (no io_connect_t)");
            return;
        }
        ack(connect, notification_id);
    }

    /// 注册时保存下来的 io_connect_t（`IORegisterForSystemPower` 的返回值）；0 = 没注册上。
    #[doc(hidden)]
    pub fn power_connect() -> u32 {
        POWER_CONNECT.load(Ordering::Relaxed)
    }

    /// 注册时挂到主运行循环上的 IOKit 电源通知源（测试检查它已挂在 `kCFRunLoopCommonModes`）。
    #[doc(hidden)]
    pub fn power_run_loop_source() -> CFRef {
        POWER_SOURCE.load(Ordering::Acquire) as CFRef
    }

    /// 当前由进程持有的 App Nap 活动令牌指针（仅测试验 retain / release 生命周期）。
    #[doc(hidden)]
    pub fn app_nap_token() -> *mut c_void {
        APP_NAP_TOKEN.load(Ordering::Acquire)
    }

    /// 测试用：按 IOKit 调用回调的方式（refcon = 注册时传入的值）投递一条电源消息。
    #[doc(hidden)]
    pub fn simulate_power_message(message_type: u32, notification_id: i64) {
        // IOKit 把通知号直接放在 argument 指针位里（IOPMLib.h：`(long)messageArgument`），不是指向它的指针
        power_callback(std::ptr::null_mut(), 0, message_type, notification_id as *mut c_void);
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

    /// 单对象参数消息（如 `endActivity:`）
    unsafe fn send_obj(receiver: Object, selector: Selector, argument: Object) {
        let function: unsafe extern "C" fn(Object, Selector, Object) =
            std::mem::transmute(objc_msgSend as *const ());
        function(receiver, selector, argument);
    }

    /// RAII 封装的 macOS `NSProcessInfo` 后台活动断言：构造时显式 `objc_retain` 返回的 autoreleased 令牌，
    /// Drop 时调用 `endActivity:` 并 `objc_release`，避免 autorelease pool 排空即释放或退出时泄漏（Issue #710）。
    pub struct AppNapActivity {
        token: Object,
    }

    unsafe impl Send for AppNapActivity {}

    impl AppNapActivity {
        /// 以与原生 `DSModel.controlLoopActivityOptions` 相同的标志启动活动断言并持有 +1 引用。
        pub fn begin() -> Option<Self> {
            unsafe {
                let pool = objc_autoreleasePoolPush();
                let reason = send_cstring(
                    objc_getClass(b"NSString\0".as_ptr() as *const c_char),
                    sel_registerName(b"stringWithUTF8String:\0".as_ptr() as *const c_char),
                    b"MatchSticks Driver Station control loop and UI heartbeat watchdog\0".as_ptr() as *const c_char,
                );
                let process_info = send0(
                    objc_getClass(b"NSProcessInfo\0".as_ptr() as *const c_char),
                    sel_registerName(b"processInfo\0".as_ptr() as *const c_char),
                );
                let token = begin_activity(
                    process_info,
                    sel_registerName(b"beginActivityWithOptions:reason:\0".as_ptr() as *const c_char),
                    super::MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS,
                    reason,
                );
                let retained = if token.is_null() { std::ptr::null_mut() } else { objc_retain(token) };
                objc_autoreleasePoolPop(pool);
                (!retained.is_null()).then_some(Self { token: retained })
            }
        }

        #[doc(hidden)]
        pub fn as_ptr(&self) -> *mut c_void {
            self.token
        }

        fn into_raw(self) -> Object {
            let token = self.token;
            std::mem::forget(self);
            token
        }
    }

    impl Drop for AppNapActivity {
        fn drop(&mut self) {
            if self.token.is_null() {
                return;
            }
            unsafe {
                let pool = objc_autoreleasePoolPush();
                let process_info = send0(
                    objc_getClass(b"NSProcessInfo\0".as_ptr() as *const c_char),
                    sel_registerName(b"processInfo\0".as_ptr() as *const c_char),
                );
                send_obj(
                    process_info,
                    sel_registerName(b"endActivity:\0".as_ptr() as *const c_char),
                    self.token,
                );
                objc_release(self.token);
                self.token = std::ptr::null_mut();
                objc_autoreleasePoolPop(pool);
            }
        }
    }

    /// 关闭 App Nap（与原生 DSModel.start() / controlLoopActivityOptions 同口径）。
    /// 返回的 autoreleased 令牌经 `objc_retain` 保活后存入 `APP_NAP_TOKEN`，直至 `end_app_nap()` 或进程退出。
    pub fn disable_app_nap() {
        let next = AppNapActivity::begin().map(AppNapActivity::into_raw).unwrap_or(std::ptr::null_mut());
        let previous = APP_NAP_TOKEN.swap(next, Ordering::AcqRel);
        if !previous.is_null() {
            drop(AppNapActivity { token: previous });
        }
    }

    /// 结束并释放进程持有的 App Nap 活动断言（`endActivity:` + `objc_release`）。
    pub fn end_app_nap() {
        let previous = APP_NAP_TOKEN.swap(std::ptr::null_mut(), Ordering::AcqRel);
        if !previous.is_null() {
            drop(AppNapActivity { token: previous });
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
        install_with_lock_notification_and_ack(sink, monitor, lock_notification, None);
    }

    /// 同上，并可替换电源确认的落点（测试用：不真的向 IOKit 确认任何电源变更）。
    #[doc(hidden)]
    pub fn install_with_lock_notification_and_ack(
        sink: Sink,
        monitor: MonitorSink,
        lock_notification: &'static str,
        ack: Option<AckSink>,
    ) {
        if SINK.set(sink).is_err() {
            return;
        }
        if let Some(ack) = ack {
            let _ = ACK.set(ack);
        }
        disable_app_nap();
        unsafe {
            let pool = objc_autoreleasePoolPush();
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
            // 系统睡眠（IOKit）：挂到 kCFRunLoopCommonModes，菜单跟踪等模态运行循环期间同样能即时收到睡眠通知
            let mut port: *mut c_void = std::ptr::null_mut();
            let mut notifier: u32 = 0;
            let connect = IORegisterForSystemPower(std::ptr::null_mut(), &mut port, power_callback, &mut notifier);
            let registered = connect != 0;
            POWER_CONNECT.store(connect, Ordering::Relaxed);
            POWER_PORT.store(port, Ordering::Relaxed);
            POWER_NOTIFIER.store(notifier, Ordering::Relaxed);
            let source = if registered { IONotificationPortGetRunLoopSource(port) } else { std::ptr::null() };
            POWER_SOURCE.store(source as *mut c_void, Ordering::Release);
            if !source.is_null() {
                CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            }
            let active = registered && !source.is_null() && !workspace_center.is_null() && !distributed.is_null();
            monitor(if active { LifecycleMonitor::ACTIVE } else { LifecycleMonitor::UNAVAILABLE });
            if !active {
                eprintln!("lifecycle monitor unavailable: iokit={registered} workspace_center={} distributed={}",
                          !workspace_center.is_null(), !distributed.is_null());
            }
            objc_autoreleasePoolPop(pool);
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
        // 睡眠（WM_POWERBROADCAST）与锁屏 / 切用户（WM_WTSSESSION_CHANGE）两路都必须有人收；缺一路就按不可用上报
        let reported = super::windows_monitor_state(state.0, state.1);
        monitor(reported);
        if reported != LifecycleMonitor::ACTIVE {
            eprintln!("lifecycle monitor unavailable: subclassed={} session_notification={}", state.0, state.1);
        }
    }

    const SUBCLASS_ID: usize = 0x4D44_5301;
}

// MARK: Linux

#[cfg(target_os = "linux")]
mod platform {
    use super::{Login1SessionChanges, MonitorSink, Sink, Lifecycle, LOGIN1_SESSION_PROPERTIES_RULE};
    use std::collections::HashMap;
    use std::future::poll_fn;
    use std::pin::Pin;
    use std::sync::OnceLock;
    use std::time::Duration;
    use zbus::message::Message;
    use zbus::{Connection, MessageStream};
    use futures_core::Stream;

    static SINK: OnceLock<Sink> = OnceLock::new();

    pub fn install_with(sink: Sink, monitor: MonitorSink) {
        if SINK.set(sink).is_err() {
            return;
        }
        std::thread::Builder::new()
            .name("ds-lifecycle".into())
            .spawn(move || {
                let ledger = super::WatcherLedger::new(monitor.clone());
                // 先确认 logind 信号源存在；缺失时不创建四条 watcher，也不让协调线程陪它们永久等待。
                if !zbus::block_on(login1_is_on_the_bus()) {
                    ledger.publish_unavailable();
                    return;
                }
                let mut watchers = Vec::new();
                for (index, (bus, rule, handler)) in [
                    (Bus::System, "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'", handle_prepare_for_sleep as Handler),
                    (Bus::System, LOGIN1_SESSION_PROPERTIES_RULE, handle_session_properties as Handler),
                    (Bus::Session, "type='signal',interface='org.freedesktop.ScreenSaver',member='ActiveChanged'", handle_active_changed as Handler),
                    (Bus::Session, "type='signal',interface='org.gnome.ScreenSaver',member='ActiveChanged'", handle_active_changed as Handler),
                ].into_iter().enumerate() {
                    match watch(ledger.clone(), index as u8, bus, rule, handler) {
                        Ok(watcher) => watchers.push(watcher),
                        Err(error) => eprintln!("lifecycle watcher {rule}: {error}"),
                    }
                }
                // 任一条规则没订阅上，对应的边界就没人报；不可用统一经账本去重。
                if watchers.len() < 4 {
                    ledger.publish_unavailable();
                } else {
                    // 已有线程抢先退出时它自己已经报过不可用，这一步就不会再把监视器说成可用
                    ledger.publish_active();
                }
                // 只是陪着线程到进程结束；上报不在这里做——谁先退出谁上报（见 WatcherLedger）
                for watcher in watchers {
                    if watcher.join().is_err() {
                        eprintln!("lifecycle watcher panicked; coverage is incomplete");
                    }
                }
            })
            .ok();
    }

    type Handler = fn(&Message) -> Option<i32>;

    /// 系统总线上现在有没有 logind 的主人。AddMatch 不要求规则里的知名名有主人：没装 systemd-logind 的发行版、容器里，
    /// 四条规则照样订阅得上，睡眠 / 锁屏 / 切换用户却没有任何信号源，监视器不能报「可用」（#185）。
    /// 问不出来（系统总线连不上、调用出错）也当没有：确认不了信号源在，就不能说它在看。
    /// 只在启动时问这一次，logind 在应用启动之后才拉起来的不动态追踪。只问 logind：屏保的两个知名名没有主人时不算，
    /// 没有屏保的桌面本来就没有锁屏这条边界，睡眠与切换用户仍由 logind 覆盖。
    async fn login1_is_on_the_bus() -> bool {
        // 总线调用的出错和知名名解析的出错都能并进 zbus::Error，末尾也要带 ?，不然这一段的出错类型会被定成前者
        let answer: zbus::Result<bool> = async {
            let connection = Connection::system().await?;
            let name = zbus::names::WellKnownName::try_from(super::LOGIN1_NAME)?;
            Ok(zbus::fdo::DBusProxy::new(&connection).await?.name_has_owner(name.into()).await?)
        }
        .await;
        match answer {
            Ok(true) => true,
            Ok(false) => false,
            Err(error) => {
                eprintln!("lifecycle watcher: cannot tell whether {} is on the system bus: {error}", super::LOGIN1_NAME);
                false
            }
        }
    }

    /// PrepareForSleep(true) = 即将睡眠；false = 已唤醒，不触发。
    fn handle_prepare_for_sleep(message: &Message) -> Option<i32> {
        match message.body().deserialize::<(bool,)>() {
            Ok((true,)) => Some(Lifecycle::SYSTEM_SLEEP),
            _ => None,
        }
    }

    pub fn handle_session_properties(message: &Message) -> Option<i32> {
        // body() 按值返回：先绑定到局部变量，反序列化出的 Value 才有地方借
        let body = message.body();
        let (iface, changed, _): (String, HashMap<String, zbus::zvariant::Value>, Vec<String>) =
            body.deserialize().ok()?;
        super::login1_property_reason(&iface, session_changes(&changed))
    }

    /// 变化的属性里取本模块关心的两个布尔值；没带、或类型不是 b，都当作没带。
    fn session_changes(changed: &HashMap<String, zbus::zvariant::Value>) -> Login1SessionChanges {
        let boolean = |name: &str| changed.get(name).and_then(|value| bool::try_from(value.clone()).ok());
        Login1SessionChanges { locked_hint: boolean("LockedHint"), active: boolean("Active") }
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
    /// 线程带着它在账本（`ledger`）里的退出守卫：以任何方式结束都算失活。
    fn watch(ledger: super::WatcherLedger, index: u8, bus: Bus, rule: &'static str, handler: Handler)
        -> Result<std::thread::JoinHandle<()>, String> {
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
        let thread = std::thread::Builder::new()
            .name("ds-lifecycle-watch".into())
            .spawn(move || {
                // 先建守卫：从这句之后，线程的任何退出路径都会走到账本
                let _exit = ledger.guard(index);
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
