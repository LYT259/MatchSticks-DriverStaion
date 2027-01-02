//! 全局停机键的只读监听（ADR-0021）：应用未聚焦时的 Space / Enter / Backspace。
//!
//! 红线：不注册系统热键——`RegisterHotKey` / `tauri-plugin-global-shortcut` 会全局吞掉空格和回车。
//! 这里只做只读观察：事件原样放行，空闲时桥接层自己会忽略「别的应用里的停机键」。
//! 监听只看三个键码，不记录、不转发任何其他按键。
//!
//! 就绪状态如实上报给桥接层（`ds_core_set_global_stop_state`）：未就绪时后端拒绝使能，回环探针会话除外。
//!   macOS   CGEventTap（session tap，listenOnly）+ 输入监控权限 + 安全输入检测；监听循环另有存活探测
//!   Windows WH_KEYBOARD_LL 低级钩子（只观察、总是 CallNextHookEx）；钩子回调靠本线程的消息泵投递，所以存活
//!           证据 = 消息泵在转。这只是必要条件：泵在转不等于钩子还挂着（见 Windows 段 watchdog 的说明）
//!   Linux   X11 XInput2 原始按键事件（root 窗口上被动接收、订阅所有设备并按设备层级去重，不抓键）；Wayland 没有
//!           全局只读观察的手段，如实上报 notSupported
use crate::ffi::{Core, GLOBAL_STOP, StopKey, StopSource};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

// MARK: 键码映射（纯函数）

/// macOS 虚拟键码（与原生 Shortcuts.swift 同一套）：49 Space、36 Return、76 小键盘 Enter、51 Backspace。
pub fn stop_key_from_mac_virtual_key(code: u16) -> Option<i32> {
    match code {
        49 => Some(StopKey::SPACE),
        36 | 76 => Some(StopKey::ENTER),
        51 => Some(StopKey::BACKSPACE),
        _ => None,
    }
}

/// Windows 虚拟键码：VK_SPACE、VK_RETURN、VK_BACK。
pub fn stop_key_from_windows_vk(vk: u32) -> Option<i32> {
    match vk {
        0x20 => Some(StopKey::SPACE),
        0x0D => Some(StopKey::ENTER),
        0x08 => Some(StopKey::BACKSPACE),
        _ => None,
    }
}

/// X11 keysym：XK_space、XK_Return、XK_KP_Enter、XK_BackSpace。带修饰位的 keysym（如 Ctrl+Space）不算。
pub fn stop_key_from_x11_keysym(keysym: u32) -> Option<i32> {
    match keysym {
        0x20 => Some(StopKey::SPACE),
        0xFF0D | 0xFF8D => Some(StopKey::ENTER),
        0xFF08 => Some(StopKey::BACKSPACE),
        _ => None,
    }
}

/// XInput2 原始按键事件订阅在哪些设备上（`XISelectEvents` 的 deviceid；x11rb 0.13 没有这两个常量，取值出自 XInput2.h）：
/// `XIAllDevices = 0` 是主设备 + 从设备，一次物理按键会各发一条；`XIAllMasterDevices = 1` 只有主设备。
///
/// 订阅所有设备。只订阅主设备时，被客户端从主设备上摘下来的键盘（浮动从设备：`xinput float`、部分 KVM 与输入共享
/// 工具）没有主设备，它的后台停机键就收不到（Issue #148）。多出来的那一份（已挂载从设备的拷贝）由层级过滤丢掉，
/// 见 [`X11Hierarchy`]。
/// 实测（实体 Linux 主机的 Xvfb，XTEST 假按键）：订阅 0 时 12 次按键收到 24 条（从设备一条、主设备一条，紧挨着到）；
/// 订阅 1 时恰好 12 条，keycode 相同。
pub const X11_RAW_KEY_DEVICES: u16 = 0;

// MARK: X11 设备层级（纯逻辑，三平台可测；Linux 的事件循环只是把 XIQueryDevice 的回复折成设备记录交给它）

/// XIQueryDevice 报告的设备用途（XInput2.h）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum X11DeviceUse {
    /// 没有挂在任何主设备上的从设备
    FloatingSlave,
    MasterPointer,
    MasterKeyboard,
    SlavePointer,
    SlaveKeyboard,
}

impl X11DeviceUse {
    /// 按线上取值折过来（XInput2.h：XIMasterPointer 1、XIMasterKeyboard 2、XISlavePointer 3、XISlaveKeyboard 4、
    /// XIFloatingSlave 5）。不认识的值返回 None，那条设备记录不进表。
    pub fn from_wire(value: u16) -> Option<Self> {
        match value {
            1 => Some(Self::MasterPointer),
            2 => Some(Self::MasterKeyboard),
            3 => Some(Self::SlavePointer),
            4 => Some(Self::SlaveKeyboard),
            5 => Some(Self::FloatingSlave),
            _ => None,
        }
    }
}

/// 一条设备记录里监听用得着的部分（XIQueryDevice 的 XIDeviceInfo）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct X11Device {
    pub id: u16,
    pub usage: X11DeviceUse,
    /// 从设备挂在哪个主设备上。主设备的 attachment 是与它配对的另一个主设备；浮动从设备的 attachment
    /// 没有定义（XI2proto.h），所以认浮动设备只看 usage。
    pub attachment: u16,
}

impl X11Device {
    /// 已挂在主键盘上的从键盘：它每发一条原始按键，主键盘那份也跟着来一份。
    pub fn is_attached_slave_keyboard(self) -> bool {
        self.usage == X11DeviceUse::SlaveKeyboard && self.attachment != 0
    }
}

/// 一条原始按键事件上报还是丢弃。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RawKeyVerdict {
    /// 上报：主键盘那份，或者没有主设备的浮动键盘的唯一一份
    Report,
    /// 丢弃：已挂载从键盘那份，主键盘那份跟在后面
    Drop,
}

/// 设备层级表：一条原始按键事件上报还是丢弃，只看它。表来自 XIQueryDevice，起来时建一次，之后每收到
/// XI_HierarchyChanged 就整个换掉。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct X11Hierarchy {
    devices: HashMap<u16, X11Device>,
}

impl X11Hierarchy {
    /// 按服务器报的设备表整个换掉。
    pub fn rebuild(&mut self, devices: impl IntoIterator<Item = X11Device>) {
        self.devices.clear();
        self.devices.extend(devices.into_iter().map(|device| (device.id, device)));
    }

    pub fn get(&self, id: u16) -> Option<X11Device> {
        self.devices.get(&id).copied()
    }

    pub fn len(&self) -> usize {
        self.devices.len()
    }

    pub fn is_empty(&self) -> bool {
        self.devices.is_empty()
    }

    /// 一条原始按键事件（按它的 deviceid）上报还是丢弃。
    ///
    /// 只丢「已挂在主键盘上的从键盘」那一份：它的主键盘那份跟在后面，两份都报会让一次物理按键报两次停机键。
    /// 其余一律上报：主键盘那份、没有主设备的浮动键盘那份（Issue #148）、不在表里的设备。宁可多报不可漏报——
    /// 停机键的动作只有急停、失能、自动阶段中止三种，都是单向的停止（CoreBridge.stopAction），重复上报是把同一个
    /// 停止动作再做一次；漏报是操作员按了停机键而机器人没停。
    pub fn raw_key_verdict(&self, deviceid: u16) -> RawKeyVerdict {
        match self.devices.get(&deviceid) {
            Some(device) if device.is_attached_slave_keyboard() => RawKeyVerdict::Drop,
            _ => RawKeyVerdict::Report,
        }
    }
}

// MARK: keycode → 停机键（纯逻辑，三平台可测；X11 的事件循环只是它的数据来源与调用方）

/// 一次 keycode 查询的结果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyLookup {
    /// 该 keycode 的任一层 keysym 是停机键
    StopKey(i32),
    /// 不是停机键（包括超出表范围的 keycode）
    NotStopKey,
}

/// 主键盘的 keycode → 停机键 表。数据来自核心协议的 `GetKeyboardMapping`（一次同步 IPC），
/// 所以查表必须只查内存：换表只由 `MappingNotify` 触发。
pub struct StopKeyTable {
    first: u8,
    per_keycode: usize,
    keysyms: Vec<u32>,
    cache: HashMap<u8, Option<i32>>,
    reloads: usize,
}

impl StopKeyTable {
    /// `keysyms` 是 `GetKeyboardMapping` 的原样结果：从 keycode `first` 起，每个 keycode `per_keycode` 层。
    pub fn new(first: u8, per_keycode: usize, keysyms: Vec<u32>) -> Result<Self, &'static str> {
        if per_keycode == 0 {
            return Err("empty keyboard mapping");
        }
        if keysyms.len() % per_keycode != 0 {
            return Err("keyboard mapping is not a whole number of keycodes");
        }
        Ok(Self { first, per_keycode, keysyms, cache: HashMap::new(), reloads: 0 })
    }

    /// 该 keycode 的任一层 keysym 是停机键才返回它。所有结果都进缓存（包括「不是停机键」和「不在表的范围里」），
    /// 留到下一次换表；keycode 只有一个字节，缓存最多 256 项。
    fn stop_key_in_table(&mut self, keycode: u8) -> Option<i32> {
        if let Some(found) = self.cache.get(&keycode) {
            return *found;
        }
        let index = keycode.checked_sub(self.first).map(usize::from);
        let found = index
            .and_then(|index| self.keysyms.get(index * self.per_keycode..(index + 1) * self.per_keycode))
            .and_then(|layers| layers.iter().copied().find_map(stop_key_from_x11_keysym));
        self.cache.insert(keycode, found);
        found
    }

    /// 查一个 keycode。只查内存，不触发任何 IPC。
    pub fn lookup(&mut self, keycode: u8) -> KeyLookup {
        match self.stop_key_in_table(keycode) {
            Some(key) => KeyLookup::StopKey(key),
            None => KeyLookup::NotStopKey,
        }
    }

    /// 换一张表（重新取 `GetKeyboardMapping` 的结果）。只应在 `MappingNotify` 时调用。
    pub fn reload(&mut self, per_keycode: usize, keysyms: Vec<u32>) -> Result<(), &'static str> {
        let mut fresh = Self::new(self.first, per_keycode, keysyms)?;
        fresh.reloads = self.reloads + 1;
        *self = fresh;
        Ok(())
    }

    /// 重载次数。普通按键敲多少次它都不该变。
    pub fn reloads(&self) -> usize {
        self.reloads
    }

    /// 已有查询结果的 keycode 数。
    pub fn cached_keycodes(&self) -> usize {
        self.cache.len()
    }
}

pub const WAYLAND_SESSION: &str = "Wayland sessions cannot observe keys globally";
pub const NO_DISPLAY_SERVER: &str = "no display server to listen on";

/// Linux 上这份会话能不能做全局只读监听。`Err(原因)` = 没有可监听的全局事件源，必须如实报 `notSupported`，
/// 绝不能连上什么就报就绪。三个参数取自环境变量 `XDG_SESSION_TYPE` / `WAYLAND_DISPLAY` / `DISPLAY`。
pub fn linux_session_decision(
    session_type: Option<&str>,
    wayland_display: Option<&str>,
    display: Option<&str>,
) -> Result<(), &'static str> {
    // Wayland 下 XWayland 只看得到 X 客户端的按键：不是全局观察。只有会话明示是 X11 才信 X；
    // 设了 WAYLAND_DISPLAY 而没写会话类型，按 Wayland 处理。
    let explicit_x11 = session_type == Some("x11");
    if session_type == Some("wayland") || (!explicit_x11 && wayland_display.is_some()) {
        return Err(WAYLAND_SESSION);
    }
    if display.is_none() {
        // 没有 X 可连（串口 / 纯 SSH 会话）：无处监听
        return Err(NO_DISPLAY_SERVER);
    }
    Ok(())
}

// MARK: 就绪状态

/// Windows 看门狗：消息泵多久没转算失效
pub const WINDOWS_WATCHDOG_STALE_AFTER_MS: u64 = 2_000;

/// Windows 看门狗一次采样后该上报什么（纯函数，三平台可测）。`stale_millis` = 消息泵最近一次转动距今；
/// `listener_running` 是发出探测之后对「监听线程仍在运行」的复核。`None` = 这一拍什么都不报：监听线程已经退出时
/// 它自己会上报未就绪（并把状态锁死），看门狗晚到的这一拍不得再写回就绪。
pub fn watchdog_evidence(stale_millis: u64, listener_running: bool) -> Option<i32> {
    if !listener_running {
        return None;
    }
    Some(if stale_millis > WINDOWS_WATCHDOG_STALE_AFTER_MS {
        GLOBAL_STOP::LISTENER_UNAVAILABLE
    } else {
        GLOBAL_STOP::READY
    })
}

/// 就绪状态的唯一出口：去重后报给桥接层；监听线程退出（`retire`）之后锁死，任何上报都不再生效。
#[derive(Clone)]
pub struct Readiness(Arc<ReadinessShared>);

struct ReadinessShared {
    state: Mutex<ReadinessState>,
    core: Core,
}

/// 上一次报出去的状态，以及监听线程是否已经退出。
struct ReadinessState {
    last: i32,
    retired: bool,
}

impl Readiness {
    pub fn new(core: Core) -> Self {
        Self(Arc::new(ReadinessShared {
            state: Mutex::new(ReadinessState { last: GLOBAL_STOP::NOT_REPORTED, retired: false }),
            core,
        }))
    }

    /// 上报；状态没变则不打扰桥接层，监听线程退出之后一律不报。返回是否发生变化。
    pub fn publish(&self, state: i32) -> bool {
        let mut last = self.0.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if last.retired || last.last == state {
            return false;
        }
        last.last = state;
        self.0.core.set_global_stop_state(state);
        true
    }

    /// 监听线程退出时调用：上报未就绪，并从此锁死。判定与上报在同一把锁里：看门狗那一拍要么赶在锁死之前
    /// （随后被这里的未就绪盖掉），要么落在之后（被拒），不存在「未就绪已报、又晚到一个就绪」的交错。
    pub fn retire(&self) {
        let mut last = self.0.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        last.retired = true;
        if last.last != GLOBAL_STOP::LISTENER_UNAVAILABLE {
            last.last = GLOBAL_STOP::LISTENER_UNAVAILABLE;
            self.0.core.set_global_stop_state(GLOBAL_STOP::LISTENER_UNAVAILABLE);
        }
    }

    fn core(&self) -> &Core {
        &self.0.core
    }

    /// 把监听到的停机键交给桥接层裁决。全局来源：输入焦点与修饰键只有前台来源才有意义。
    fn report(&self, key: i32) -> i32 {
        self.core().stop_key(key, StopSource::GLOBAL, false, false)
    }
}

/// 启动全局停机监听（每个进程一次）。`core` 必须是 UI 驱动的同一个桥接实例。
pub fn spawn_global_stop_listener(core: Core) {
    let readiness = Readiness::new(core);
    std::thread::Builder::new()
        .name("ds-global-stop".into())
        .spawn(move || platform::run(readiness))
        .ok();
}

/// Linux：X11 停机键监听在一条连接上的状态。测试在真 X 服务器上喂真事件（tests/stop_keys_linux.rs）。
#[cfg(target_os = "linux")]
#[doc(hidden)]
pub use platform::X11Listener;

/// 请求系统授予「输入监控」（macOS 首次调用会弹系统提示；已授权时立即返回 true）。
/// 其余平台没有对应权限，恒为 0。返回 1 = 已授权 / 已发起请求。
pub fn request_listen_access() -> i32 {
    u8::from(platform::request_listen_access()) as i32
}

#[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
mod platform {
    use super::{Readiness, GLOBAL_STOP};

    pub fn run(readiness: Readiness) {
        readiness.publish(GLOBAL_STOP::NOT_SUPPORTED);
        loop {
            std::thread::sleep(Duration::from_secs(3600));
        }
    }

    pub fn request_listen_access() -> bool {
        false
    }
}

// MARK: macOS 监听循环的判定（纯逻辑，三平台可测；macOS 的循环只是系统事实的来源与动作的执行者）

/// macOS 看门狗：监听循环多久没转算卡死
pub const MACOS_WATCHDOG_STALE_AFTER_MS: u64 = 2_000;

/// 有 tap 时这一拍该上报什么（纯函数）。权限被撤 → 等权限；tap 被系统停用且重新启用无效 → 监听不可用；
/// 安全输入打开 → 安全输入；其余 → 就绪。
pub fn macos_tap_state(listen_access: bool, tap_enabled: bool, secure_input: bool) -> i32 {
    if !listen_access {
        GLOBAL_STOP::PERMISSION_REQUIRED
    } else if !tap_enabled {
        GLOBAL_STOP::LISTENER_UNAVAILABLE
    } else if secure_input {
        GLOBAL_STOP::SECURE_INPUT
    } else {
        GLOBAL_STOP::READY
    }
}

/// macOS 看门狗一拍该上报什么（纯函数，三平台可测）。`last_probe` = 监听循环最近一次转动的时刻（进程启动后的毫秒数），
/// None = 此刻没有 tap 在转（没权限、tap 建不出来、tap 被系统回收）。没有 tap 时循环自己在报「等权限 / 不可用」，
/// 看门狗没有可判的对象，更不得凭上一段 tap 留下的旧探测把「等权限」改写成「监听卡死」（Issue #177 的抖动）。
pub fn macos_watchdog_evidence(last_probe: Option<u64>, now_millis: u64) -> Option<i32> {
    let last = last_probe?;
    (now_millis.saturating_sub(last) > MACOS_WATCHDOG_STALE_AFTER_MS).then_some(GLOBAL_STOP::LISTENER_UNAVAILABLE)
}

/// 监听循环的存活探测账：循环每转一拍记一次时刻，手里没有 tap 时清空。监听线程与看门狗线程共用这一份。
#[derive(Clone, Debug, Default)]
pub struct LivenessProbe(Arc<std::sync::atomic::AtomicU64>);

impl LivenessProbe {
    /// 循环转了一拍。
    pub fn tick(&self, now_millis: u64) {
        // 0 专用作「没有 tap 在转」的记号；进程启动后的头一毫秒记成 1
        self.0.store(now_millis.max(1), std::sync::atomic::Ordering::Relaxed);
    }

    /// 手里没有 tap 了：之前记下的探测不再算数。
    pub fn release(&self) {
        self.0.store(0, std::sync::atomic::Ordering::Relaxed);
    }

    /// 最近一次转动的时刻；None = 没有 tap 在转。
    pub fn last_tick(&self) -> Option<u64> {
        match self.0.load(std::sync::atomic::Ordering::Relaxed) {
            0 => None,
            last => Some(last),
        }
    }
}

/// 事件 tap 的标识（生产里是 CFMachPort；这里只用一个整数，判定逻辑不碰指针）。
pub type TapId = usize;

/// macOS 监听循环用到的系统调用。生产实现包着 CoreGraphics / CoreFoundation；测试换成按剧本回答的假系统。
pub trait MacListenSystem {
    /// CGPreflightListenEventAccess：输入监控是否已授权
    fn listen_access(&self) -> bool;
    /// CGEventTapCreate：None = 没建出来
    fn create_tap(&mut self) -> Option<TapId>;
    /// 把新建的 tap 挂到本线程的运行循环上
    fn attach_tap(&mut self, tap: TapId);
    /// CGEventTapIsEnabled
    fn tap_enabled(&self, tap: TapId) -> bool;
    /// CGEventTapEnable(true)
    fn enable_tap(&mut self, tap: TapId);
    /// IsSecureEventInputEnabled
    fn secure_input(&self) -> bool;
    /// 转一小会儿运行循环；true = 返回 kCFRunLoopRunFinished（运行循环里没有源了：tap 被系统回收）
    fn run_loop(&mut self, tap: TapId) -> bool;
    /// 丢掉被回收的 tap
    fn discard_tap(&mut self, tap: TapId);
    /// 手里没有 tap 可跑时等一个探测间隔
    fn wait(&mut self);
    /// 现在的时刻（进程启动后的毫秒数）
    fn now_millis(&self) -> u64;
}

/// macOS 全局停机监听的状态机：手里有没有 tap、这一拍上报什么、存活探测记什么。
pub struct MacListener {
    tap: Option<TapId>,
    probe: LivenessProbe,
    readiness: Readiness,
}

impl MacListener {
    pub fn new(readiness: Readiness) -> Self {
        Self { tap: None, probe: LivenessProbe::default(), readiness }
    }

    /// 给看门狗线程用的存活探测账。
    pub fn probe(&self) -> LivenessProbe {
        self.probe.clone()
    }

    /// 跑一拍：没有 tap 就先看权限、再建 tap；有 tap 就判这一拍的状态、上报、记探测、转运行循环。
    pub fn step<S: MacListenSystem>(&mut self, system: &mut S) {
        let tap = match self.tap {
            Some(tap) => tap,
            None => {
                // 手里没有 tap（从没建过，或上一拍被系统回收）：存活探测清空。看门狗只凭它判「循环是不是卡死」；
                // 没有这一下，上一段 tap 留下的旧探测会在 2 秒后把「等权限」改写成「监听不可用」（Issue #177）。
                self.probe.release();
                if !system.listen_access() {
                    // 未授权：不建 tap，等用户在「权限与帮助」里发起请求
                    self.readiness.publish(GLOBAL_STOP::PERMISSION_REQUIRED);
                    system.wait();
                    return;
                }
                let Some(created) = system.create_tap() else {
                    self.readiness.publish(GLOBAL_STOP::LISTENER_UNAVAILABLE);
                    system.wait();
                    return;
                };
                self.tap = Some(created);
                system.attach_tap(created);
                created
            }
        };
        let listen_access = system.listen_access();
        let tap_enabled = if !listen_access {
            false
        } else if !system.tap_enabled(tap) {
            // tap 被系统停用：先尝试恢复，仍不可用才报未就绪
            system.enable_tap(tap);
            system.tap_enabled(tap)
        } else {
            true
        };
        let secure_input = listen_access && tap_enabled && system.secure_input();
        self.readiness.publish(macos_tap_state(listen_access, tap_enabled, secure_input));
        self.probe.tick(system.now_millis());
        if system.run_loop(tap) {
            // 运行循环没有源了（tap 被系统回收）：丢掉它和它的存活证据，下一轮重建
            system.discard_tap(tap);
            self.tap = None;
            self.probe.release();
        }
    }
}

// MARK: macOS — CGEventTap listenOnly

#[cfg(target_os = "macos")]
mod platform {
    use super::{LivenessProbe, MacListenSystem, MacListener, Readiness, TapId, macos_watchdog_evidence};
    use std::ffi::{c_double, c_int, c_long, c_void};
    use std::sync::atomic::{AtomicPtr, Ordering};
    use std::sync::OnceLock;
    use std::time::{Duration, Instant};

    type CFRef = *const c_void;
    type MachPortRef = *mut c_void;
    type CGEventRef = *mut c_void;
    type CGEventTapProxy = *mut c_void;
    type CGEventTapCallBack = extern "C" fn(CGEventTapProxy, c_int, CGEventRef, *mut c_void) -> CGEventRef;

    const K_CG_SESSION_EVENT_TAP: c_int = 1;
    const K_CG_HEAD_INSERT_EVENT_TAP: c_int = 0;
    /// 只读：事件原样放行，不需要辅助功能权限，但仍需输入监控权限才收得到事件
    const K_CG_EVENT_TAP_OPTION_LISTEN_ONLY: c_int = 1;
    const K_CG_EVENT_KEY_DOWN: c_int = 10;
    // kCGEventTapDisabledByTimeout = 0xFFFFFFFE、kCGEventTapDisabledByUserInput = 0xFFFFFFFF
    const K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT: c_int = -2;
    const K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT: c_int = -1;
    const K_CG_KEYBOARD_EVENT_KEYCODE: c_int = 9;
    // kCFRunLoopRunFinished
    const K_CF_RUN_LOOP_RUN_FINISHED: c_int = 1;
    const PROBE_INTERVAL: Duration = Duration::from_millis(250);

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventTapCreate(tap: c_int, place: c_int, options: c_int, events_of_interest: u64,
                            callback: CGEventTapCallBack, user_info: *mut c_void) -> MachPortRef;
        fn CGEventTapEnable(tap: MachPortRef, enable: bool);
        fn CGEventTapIsEnabled(tap: MachPortRef) -> bool;
        fn CGEventGetIntegerValueField(event: CGEventRef, field: c_int) -> i64;
        fn CGPreflightListenEventAccess() -> bool;
        fn CGRequestListenEventAccess() -> bool;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFMachPortCreateRunLoopSource(allocator: CFRef, port: MachPortRef, order: c_long) -> CFRef;
        fn CFRunLoopGetCurrent() -> CFRef;
        fn CFRunLoopAddSource(run_loop: CFRef, source: CFRef, mode: CFRef);
        fn CFRunLoopRemoveSource(run_loop: CFRef, source: CFRef, mode: CFRef);
        fn CFRunLoopSourceInvalidate(source: CFRef);
        fn CFMachPortInvalidate(port: MachPortRef);
        fn CFRelease(cf: CFRef);
        fn CFRunLoopRunInMode(mode: CFRef, seconds: c_double, return_after_source_handled: u8) -> c_int;
    }

    // IsSecureEventInputEnabled：安全输入（密码框等）打开时事件流读不到停机键
    #[link(name = "Carbon", kind = "framework")]
    extern "C" {
        fn IsSecureEventInputEnabled() -> bool;
    }

    static READINESS: OnceLock<Readiness> = OnceLock::new();
    static TAP: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    static STARTED: OnceLock<Instant> = OnceLock::new();

    extern "C" fn tap_callback(_proxy: CGEventTapProxy, kind: c_int, event: CGEventRef, _user: *mut c_void) -> CGEventRef {
        unsafe {
            match kind {
                K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT | K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT => {
                    // 系统因超时 / 用户操作临时停用了 tap：立即恢复（与原生 recoverDisabledTap 同）
                    let tap = TAP.load(Ordering::Relaxed);
                    if !tap.is_null() { CGEventTapEnable(tap, true); }
                }
                K_CG_EVENT_KEY_DOWN => {
                    if event.is_null() { return event; }
                    let code = CGEventGetIntegerValueField(event, K_CG_KEYBOARD_EVENT_KEYCODE);
                    if let Some(key) = super::stop_key_from_mac_virtual_key(u16::try_from(code).unwrap_or(u16::MAX)) {
                        if let Some(readiness) = READINESS.get() { readiness.report(key); }
                    }
                }
                _ => {}
            }
        }
        // listenOnly：只读观察，事件原样放行
        event
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFRunLoopDefaultMode: CFRef;
    }

    pub fn run(readiness: Readiness) {
        let _ = READINESS.set(readiness.clone());
        let _ = STARTED.set(Instant::now());
        // 判定、上报与存活探测都在 MacListener 里；这里只把 CoreGraphics / CoreFoundation 的事实交给它、执行它的动作
        let mut listener = MacListener::new(readiness.clone());
        std::thread::Builder::new()
            .name("ds-global-stop-watchdog".into())
            .spawn({
                let readiness = readiness.clone();
                let probe = listener.probe();
                move || watchdog(readiness, probe)
            })
            .ok();
        let mut system = System::new();
        loop {
            listener.step(&mut system);
        }
    }

    /// 存活探测：循环卡住（回调里阻塞、系统不再调度）超过 2 秒 → 未就绪。判定见 macos_watchdog_evidence。
    fn watchdog(readiness: Readiness, probe: LivenessProbe) {
        loop {
            std::thread::sleep(Duration::from_millis(500));
            if let Some(state) = macos_watchdog_evidence(probe.last_tick(), millis_since_start()) {
                readiness.publish(state);
            }
        }
    }

    fn millis_since_start() -> u64 {
        STARTED.get().map(|started| started.elapsed().as_millis() as u64).unwrap_or(0)
    }

    /// 为 `CFMachPort` 创建 `CFRunLoopSource`（+1）并挂到运行循环；返回该 source 供回收时移除并 `CFRelease`。
    pub(super) unsafe fn attach_port_source(run_loop: CFRef, mode: CFRef, port: MachPortRef) -> CFRef {
        let source = CFMachPortCreateRunLoopSource(std::ptr::null(), port, 0);
        if !source.is_null() {
            CFRunLoopAddSource(run_loop, source, mode);
        }
        source
    }

    /// 回收 tap 与其 `CFRunLoopSource`：移除、失效并 `CFRelease` 两个 CoreFoundation +1 对象（Issue #710）。
    pub(super) unsafe fn release_port_and_source(run_loop: CFRef, mode: CFRef, port: MachPortRef, source: CFRef) {
        if !source.is_null() {
            CFRunLoopRemoveSource(run_loop, source, mode);
            CFRunLoopSourceInvalidate(source);
            CFRelease(source);
        }
        if !port.is_null() {
            CFMachPortInvalidate(port);
            CFRelease(port as CFRef);
        }
    }

    /// 真系统：CoreGraphics / CoreFoundation 调用。只在监听线程上用。
    struct System {
        /// 当前已挂到运行循环的 `CFRunLoopSource`（+1 所有权，由 `discard_tap` / `Drop` 释放）。
        source: CFRef,
    }

    impl System {
        fn new() -> Self {
            Self { source: std::ptr::null() }
        }
    }

    impl Drop for System {
        fn drop(&mut self) {
            let source = std::mem::replace(&mut self.source, std::ptr::null());
            if !source.is_null() {
                unsafe {
                    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
                    CFRunLoopSourceInvalidate(source);
                    CFRelease(source);
                }
            }
        }
    }

    impl MacListenSystem for System {
        fn listen_access(&self) -> bool {
            unsafe { CGPreflightListenEventAccess() }
        }

        fn create_tap(&mut self) -> Option<TapId> {
            // 只读：事件原样放行
            let tap = unsafe {
                CGEventTapCreate(K_CG_SESSION_EVENT_TAP, K_CG_HEAD_INSERT_EVENT_TAP, K_CG_EVENT_TAP_OPTION_LISTEN_ONLY,
                                 1u64 << K_CG_EVENT_KEY_DOWN, tap_callback, std::ptr::null_mut())
            };
            (!tap.is_null()).then(|| tap as TapId)
        }

        fn attach_tap(&mut self, tap: TapId) {
            let previous_source = std::mem::replace(&mut self.source, std::ptr::null());
            if !previous_source.is_null() {
                unsafe {
                    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), previous_source, kCFRunLoopDefaultMode);
                    CFRunLoopSourceInvalidate(previous_source);
                    CFRelease(previous_source);
                }
            }
            TAP.store(tap as MachPortRef, Ordering::Release);
            self.source = unsafe { attach_port_source(CFRunLoopGetCurrent(), kCFRunLoopDefaultMode, tap as MachPortRef) };
        }

        fn tap_enabled(&self, tap: TapId) -> bool {
            unsafe { CGEventTapIsEnabled(tap as MachPortRef) }
        }

        fn enable_tap(&mut self, tap: TapId) {
            unsafe { CGEventTapEnable(tap as MachPortRef, true) }
        }

        fn secure_input(&self) -> bool {
            unsafe { IsSecureEventInputEnabled() }
        }

        fn run_loop(&mut self, _tap: TapId) -> bool {
            unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, 0) == K_CF_RUN_LOOP_RUN_FINISHED }
        }

        fn discard_tap(&mut self, tap: TapId) {
            TAP.store(std::ptr::null_mut(), Ordering::Release);
            let source = std::mem::replace(&mut self.source, std::ptr::null());
            unsafe {
                release_port_and_source(CFRunLoopGetCurrent(), kCFRunLoopDefaultMode, tap as MachPortRef, source);
            }
        }

        fn wait(&mut self) {
            std::thread::sleep(PROBE_INTERVAL);
        }

        fn now_millis(&self) -> u64 {
            millis_since_start()
        }
    }

    pub fn request_listen_access() -> bool {
        unsafe { CGPreflightListenEventAccess() || CGRequestListenEventAccess() }
    }
}

// MARK: Windows — WH_KEYBOARD_LL

#[cfg(target_os = "windows")]
mod platform {
    use super::{Readiness, GLOBAL_STOP, watchdog_evidence};
    use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
    use std::sync::OnceLock;
    use std::time::{Duration, Instant};
    use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, GetMessageW, PostThreadMessageW, SetWindowsHookExW, TranslateMessage,
        UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, MSG, WH_KEYBOARD_LL, WM_APP, WM_KEYDOWN, WM_SYSKEYDOWN,
    };

    const PING: u32 = WM_APP + 0x5D53; // "MS"

    static READINESS: OnceLock<Readiness> = OnceLock::new();
    /// 监听线程的消息泵所在线程；0 = 监听线程没在跑
    static THREAD_ID: AtomicU32 = AtomicU32::new(0);
    /// 消息泵最近一次转动的时间戳（毫秒）
    static LAST_PUMP: AtomicU64 = AtomicU64::new(0);
    static STARTED: OnceLock<Instant> = OnceLock::new();

    unsafe extern "system" fn low_level_keyboard(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 {
            LAST_PUMP.store(millis_since_start(), Ordering::Relaxed);
            let kind = wparam as u32;
            if (kind == WM_KEYDOWN || kind == WM_SYSKEYDOWN) && lparam != 0 {
                let info = &*(lparam as *const KBDLLHOOKSTRUCT);
                if let Some(key) = super::stop_key_from_windows_vk(info.vkCode) {
                    if let Some(readiness) = READINESS.get() { readiness.report(key); }
                }
            }
        }
        // 只读观察：原样放行，空闲时也不会吞掉别的应用的空格 / 回车
        CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
    }

    pub fn run(readiness: Readiness) {
        let _ = READINESS.set(readiness.clone());
        let _ = STARTED.set(Instant::now());
        std::thread::Builder::new()
            .name("ds-global-stop-watchdog".into())
            .spawn({
                let readiness = readiness.clone();
                move || watchdog(readiness)
            })
            .ok();
        unsafe {
            let module = GetModuleHandleW(std::ptr::null());
            let hook: HHOOK = SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard), module, 0);
            if hook.is_null() {
                // 钩子没装上，本线程到此为止：没有之后恢复的路径，状态锁死为未就绪
                readiness.retire();
                return;
            }
            THREAD_ID.store(GetCurrentThreadId(), Ordering::Relaxed);
            readiness.publish(GLOBAL_STOP::READY);
            let mut message: MSG = std::mem::zeroed();
            // GetMessageW：> 0 取到消息，0 = 收到 WM_QUIT，-1 = 出错。后两种都意味着泵停了，钩子再也收不到按键
            while GetMessageW(&mut message, std::ptr::null_mut(), 0, 0) > 0 {
                LAST_PUMP.store(millis_since_start(), Ordering::Relaxed);
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            THREAD_ID.store(0, Ordering::Relaxed);
            let _ = UnhookWindowsHookEx(hook);
            // 监听线程退出：上报未就绪并锁死。看门狗在它 100ms 的等待里晚到的那一拍写不回「就绪」
            readiness.retire();
        }
    }

    /// 存活探测：每 500ms 给监听线程的消息泵投一个空消息（PING），100ms 后看泵最近一次转动距今多久；
    /// 超过 2 秒没转（泵卡死、线程被挂起）就报未就绪。探测之后会复核监听线程是否还在跑：不在跑就什么都不报，
    /// 留给它自己退出时上报的未就绪。
    ///
    /// 证据的边界：PING 被处理只证明「消息泵还在转」，证明不了「钩子还挂在系统上」。低级钩子回调处理超过系统给的
    /// 时限（LowLevelHooksTimeout）时，Windows 7 及以后会**静默移除** WH_KEYBOARD_LL——不产生错误，也没有任何
    /// 通知（Microsoft 文档 LowLevelKeyboardProc：「the hook is silently removed without being called. There is no
    /// way for the application to know whether the hook is removed」）。那之后泵照常转，本探测照常上报就绪：这种
    /// 失效这里检测不到。本探测保证的只有另一半——监听线程一旦退出，状态锁死为未就绪。
    fn watchdog(readiness: Readiness) {
        loop {
            std::thread::sleep(Duration::from_millis(500));
            let thread = THREAD_ID.load(Ordering::Relaxed);
            if thread == 0 {
                continue;
            }
            unsafe {
                let _ = PostThreadMessageW(thread, PING, 0, 0);
            }
            std::thread::sleep(Duration::from_millis(100));
            let stale = millis_since_start().saturating_sub(LAST_PUMP.load(Ordering::Relaxed));
            // 发出探测之后监听线程可能已经退出：以复核时的线程状态为准
            if let Some(state) = watchdog_evidence(stale, THREAD_ID.load(Ordering::Relaxed) != 0) {
                readiness.publish(state);
            }
        }
    }

    fn millis_since_start() -> u64 {
        STARTED.get().map(|started| started.elapsed().as_millis() as u64).unwrap_or(0)
    }

    /// 没有可请求的权限。低级键盘钩子不需要授权，监听不可用是钩子没装上（见 run），不是权限问题。
    /// 返回 true 会让权限页在监听不可用时提示「输入监控权限已授予」（Issue #176）。
    pub fn request_listen_access() -> bool {
        false
    }
}

// MARK: Linux — X11 XInput2 原始按键事件

#[cfg(target_os = "linux")]
mod platform {
    use super::{KeyLookup, RawKeyVerdict, Readiness, StopKeyTable, X11Device, X11DeviceUse, X11Hierarchy, GLOBAL_STOP};
    use std::time::Duration;
    use x11rb::connection::Connection;
    use x11rb::protocol::xinput;
    use x11rb::protocol::xproto;
    use x11rb::protocol::Event;
    use x11rb::rust_connection::RustConnection;
    // x11rb 把扩展请求放在两个同名的 ConnectionExt trait 里，方法名带扩展前缀；不导入就调不到
    use x11rb::protocol::xinput::ConnectionExt as _; // xinput_xi_query_version / xinput_xi_select_events
    use x11rb::protocol::xproto::ConnectionExt as _; // get_keyboard_mapping

    pub fn run(readiness: Readiness) {
        // 会话本身没有可监听的全局事件源（Wayland、没有显示服务器）：如实报不支持。这不是会自己变好的状态，
        // 不重试、不刷屏。
        if let Err(reason) = session_decision() {
            eprintln!("global stop listener: {reason}");
            readiness.publish(GLOBAL_STOP::NOT_SUPPORTED);
            return;
        }
        loop {
            match listen(&readiness) {
                Ok(()) => return,
                Err(error) => {
                    // X 连不上 / 扩展不可用：不是安全事件，但不能假装就绪；2 秒后重试
                    eprintln!("global stop listener: {error}");
                    readiness.publish(GLOBAL_STOP::LISTENER_UNAVAILABLE);
                }
            }
            std::thread::sleep(Duration::from_secs(2));
        }
    }

    fn session_decision() -> Result<(), &'static str> {
        super::linux_session_decision(
            std::env::var("XDG_SESSION_TYPE").ok().as_deref(),
            std::env::var("WAYLAND_DISPLAY").ok().as_deref(),
            std::env::var("DISPLAY").ok().as_deref(),
        )
    }

    fn listen(readiness: &Readiness) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        let (conn, screen) = x11rb::connect(None)?;
        let root = conn.setup().roots.get(screen).map(|setup| setup.root).ok_or("no default screen")?;
        conn.xinput_xi_query_version(2, 0)?.reply()?;
        let mut listener = X11Listener::attach(&conn, root)?;
        readiness.publish(GLOBAL_STOP::READY);
        loop {
            let event = conn.wait_for_event()?;
            if let Some(stop_key) = listener.handle(&conn, &event)? {
                readiness.report(stop_key);
            }
        }
    }

    /// X11 停机键监听在一条连接上的全部状态（连接本身除外）。生产里由 listen 驱动；测试在真 X 服务器上喂真事件
    /// （tests/stop_keys_linux.rs）。
    pub struct X11Listener {
        pub hierarchy: X11Hierarchy,
        pub table: StopKeyTable,
    }

    impl X11Listener {
        /// 订阅事件并建好两张表。订阅、XIQueryDevice、GetKeyboardMapping 任一失败都返回 Err。
        pub fn attach(conn: &RustConnection, root: xproto::Window) -> Result<Self, Box<dyn std::error::Error + Send + Sync>> {
            // root 窗口上被动接收原始按键：不抓键（XGrabKey 会吞键），不影响任何客户端。
            // 订阅所有设备（见 X11_RAW_KEY_DEVICES），多出来的那一份由层级过滤丢掉。
            // 层级事件只能选在 XIAllDevices 上；同一个 deviceid 传两条掩码是后者覆盖前者（Xorg 1.21 实测），
            // 所以两个事件位放进同一个掩码字。
            conn.xinput_xi_select_events(root, &[xinput::EventMask {
                deviceid: super::X11_RAW_KEY_DEVICES,
                mask: vec![xinput::XIEventMask::RAW_KEY_PRESS | xinput::XIEventMask::HIERARCHY],
            }])?.check()?;
            let mut hierarchy = X11Hierarchy::default();
            query_hierarchy(conn, &mut hierarchy)?;
            Ok(Self { hierarchy, table: load_stop_key_table(conn)? })
        }

        /// 处理一条事件。返回 Some(停机键) = 上报它。层级变化与键盘映射变化会在这条连接上各做一次同步请求
        /// （都很少发生；按键事件本身不触发任何请求）。
        pub fn handle(&mut self, conn: &RustConnection, event: &Event) -> Result<Option<i32>, String> {
            match classify(&self.hierarchy, &mut self.table, event)? {
                X11EventStep::StopKey(stop_key) => Ok(Some(stop_key)),
                X11EventStep::ReloadHierarchy => query_hierarchy(conn, &mut self.hierarchy).map_err(|error| error.to_string()).map(|_| None),
                X11EventStep::ReloadKeymap => {
                    let (per_keycode, keysyms) = keyboard_mapping(conn).map_err(|error| error.to_string())?;
                    self.table.reload(per_keycode, keysyms)?;
                    Ok(None)
                }
                X11EventStep::Nothing => Ok(None),
            }
        }
    }

    /// XIQueryDevice 的设备范围：所有设备，主设备与从设备都要进表（XInput2.h：XIAllDevices = 0）。
    /// 与订阅用的 [`super::X11_RAW_KEY_DEVICES`] 取值相同，但含义不同（一个是收谁的事件，一个是查谁的记录），分开写。
    const XI_ALL_DEVICES: u16 = 0;

    /// 向服务器取设备表（XIQueryDevice，一次同步 IPC）。只在起来时与层级变化后调用。
    fn query_hierarchy(conn: &RustConnection, hierarchy: &mut X11Hierarchy) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
        let reply = conn.xinput_xi_query_device(XI_ALL_DEVICES)?.reply()?;
        hierarchy.rebuild(reply.infos.iter().filter_map(|info| {
            Some(X11Device { id: info.deviceid, usage: X11DeviceUse::from_wire(u16::from(info.type_))?, attachment: info.attachment })
        }));
        Ok(())
    }

    /// 一条 X 事件该做什么。
    enum X11EventStep {
        /// 上报这个停机键
        StopKey(i32),
        /// 设备层级变了：重新取设备表
        ReloadHierarchy,
        /// 键盘映射变了：重新取 keycode → keysym 表
        ReloadKeymap,
        Nothing,
    }

    /// 一条 X 事件该做什么（除 I/O 之外的逻辑）。
    fn classify(hierarchy: &X11Hierarchy, table: &mut StopKeyTable, event: &Event) -> Result<X11EventStep, String> {
        match event {
            // 查表只查内存。查不到（普通键、不在表里的 keycode）就丢弃：不在这一步里做任何同步 IPC。
            // 已挂载从键盘的那一份先丢掉（主键盘那份跟在后面），再查它是不是停机键。
            Event::XinputRawKeyPress(key) => Ok(match hierarchy.raw_key_verdict(key.deviceid) {
                RawKeyVerdict::Drop => X11EventStep::Nothing,
                RawKeyVerdict::Report => match table.lookup(u8::try_from(key.detail).unwrap_or(u8::MAX)) {
                    KeyLookup::StopKey(stop_key) => X11EventStep::StopKey(stop_key),
                    KeyLookup::NotStopKey => X11EventStep::Nothing,
                },
            }),
            // 设备层级变了（插拔、xinput float / reattach）：重新取设备表
            Event::XinputHierarchy(_) => Ok(X11EventStep::ReloadHierarchy),
            // 键盘映射变了（换键盘 / 改布局）：只有这时才重新取一次 GetKeyboardMapping
            Event::MappingNotify(_) => Ok(X11EventStep::ReloadKeymap),
            Event::Error(error) => Err(format!("X11 error event: {error:?}")),
            _ => Ok(X11EventStep::Nothing),
        }
    }

    /// 主键盘的 keycode → keysym 表（核心协议的 GetKeyboardMapping，一次同步 IPC）：每 keycode 的层数与原样的 keysym。
    fn keyboard_mapping(conn: &RustConnection) -> Result<(usize, Vec<u32>), Box<dyn std::error::Error + Send + Sync>> {
        let (first, last) = (conn.setup().min_keycode, conn.setup().max_keycode);
        let reply = conn.get_keyboard_mapping(first, last - first + 1)?.reply()?;
        Ok((usize::from(reply.keysyms_per_keycode), reply.keysyms))
    }

    fn load_stop_key_table(conn: &RustConnection) -> Result<StopKeyTable, Box<dyn std::error::Error + Send + Sync>> {
        let first = conn.setup().min_keycode;
        let (per_keycode, keysyms) = keyboard_mapping(conn)?;
        Ok(StopKeyTable::new(first, per_keycode, keysyms)?)
    }

    /// 没有可请求的权限。X11 的原始按键事件不需要授权，监听不可用是 X 连不上或扩展不可用（见 listen），
    /// 不是权限问题。返回 true 会让权限页在监听不可用时提示「输入监控权限已授予」（Issue #176）。
    pub fn request_listen_access() -> bool {
        false
    }
}

#[cfg(all(test, target_os = "macos"))]
mod macos_cf_tests {
    use super::platform::{attach_port_source, release_port_and_source};
    use std::ffi::c_void;

    type CFRef = *const c_void;
    type MachPortRef = *mut c_void;
    type CFMachPortCallBack = extern "C" fn(MachPortRef, *mut c_void, isize, *mut c_void);

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFMachPortCreate(
            allocator: CFRef,
            callout: CFMachPortCallBack,
            context: *mut c_void,
            should_free_info: *mut u8,
        ) -> MachPortRef;
        fn CFMachPortIsValid(port: MachPortRef) -> u8;
        fn CFRunLoopGetCurrent() -> CFRef;
        fn CFRunLoopContainsSource(rl: CFRef, source: CFRef, mode: CFRef) -> u8;
        fn CFRunLoopSourceIsValid(source: CFRef) -> u8;
        fn CFRetain(cf: CFRef) -> CFRef;
        fn CFRelease(cf: CFRef);
        fn CFGetRetainCount(cf: CFRef) -> isize;
        static kCFRunLoopDefaultMode: CFRef;
    }

    extern "C" fn dummy_port_cb(_port: MachPortRef, _msg: *mut c_void, _size: isize, _info: *mut c_void) {}

    #[test]
    fn release_port_and_source_invalidates_and_releases_both_cf_objects() {
        unsafe {
            let rl = CFRunLoopGetCurrent();
            let port = CFMachPortCreate(std::ptr::null(), dummy_port_cb, std::ptr::null_mut(), std::ptr::null_mut());
            assert!(!port.is_null(), "CFMachPortCreate should succeed");
            assert_eq!(CFMachPortIsValid(port), 1);

            let source = attach_port_source(rl, kCFRunLoopDefaultMode, port);
            assert!(!source.is_null(), "CFMachPortCreateRunLoopSource should succeed");
            assert_eq!(CFRunLoopContainsSource(rl, source, kCFRunLoopDefaultMode), 1);
            assert_eq!(CFRunLoopSourceIsValid(source), 1);

            // 额外 retain 一次，以便在 release_port_and_source 归还全部所有权后安全检查其已失效且引用计数回归 1。
            CFRetain(port as CFRef);
            CFRetain(source);

            release_port_and_source(rl, kCFRunLoopDefaultMode, port, source);

            assert_eq!(CFRunLoopContainsSource(rl, source, kCFRunLoopDefaultMode), 0, "source 必须从 RunLoop 移除");
            assert_eq!(CFRunLoopSourceIsValid(source), 0, "source 必须已失效");
            assert_eq!(CFMachPortIsValid(port), 0, "CFMachPort 必须已失效");
            assert_eq!(CFGetRetainCount(source), 1, "source 除测试额外持有的 +1 外不得再有泄漏引用");
            // source 内部在自身析构前会继续持有一次对 port 的引用；释放测试对 source 的额外引用后，
            // source 析构并归还对 port 的内部引用，此时 port 的引用计数必须回落到仅剩测试的 1。
            CFRelease(source);
            assert_eq!(CFGetRetainCount(port as CFRef), 1, "CFMachPort 除测试额外持有的 +1 外不得再有泄漏引用");
            CFRelease(port as CFRef);
        }
    }
}
