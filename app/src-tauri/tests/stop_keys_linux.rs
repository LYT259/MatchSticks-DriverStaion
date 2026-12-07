//! Linux X11 停机键监听的端到端用例（ADR-0021），自带 main 而不用 libtest。
//!
//! 在**私有 Xvfb** 上用 XTEST 注入假按键，验「订阅所有设备 + 按设备层级去重」在真 X 服务器上成立：
//!   ① 一次物理按键从从键盘、主键盘各来一条原始事件，只有一条变成停机键（双发消除）。
//!   ② 摘下 / 挂回一个键盘（XIChangeHierarchy）会收到 XI_HierarchyChanged，设备表随之换新：摘下的键盘在
//!      XIQueryDevice 里是浮动从设备，它那份原始按键改为上报。
//!   ③ 浮动键盘真正发出的按键在 Xvfb 上造不出来（XTEST 只能从摘不掉的 XTEST 键盘注入）。这一段用一条合成事件
//!      （deviceid = 刚摘下来的那个真设备）走生产的处理路径，输出里如实标成「合成」。
//!
//! 注入的是 Space / Return / BackSpace，绝不能打进真实桌面：只在显式点名时注入（`MDS_TEST_X11_XVFB=1`），
//! 且服务器必须长得像 Xvfb（设备表里有「Xvfb keyboard」），否则打印 skipped。
//!
//! 运行：MDS_TEST_X11_XVFB=1 xvfb-run -a -s "-screen 0 1280x800x24" cargo test --test stop_keys_linux
//! 非 Linux、没有 X11 会话、没点名、服务器不像 Xvfb：打印 skipped 并以 0 退出。

use std::process::ExitCode;

fn main() -> ExitCode {
    if !cfg!(target_os = "linux") {
        println!("stop_keys_linux: skipped (not Linux)");
        return ExitCode::SUCCESS;
    }
    #[cfg(target_os = "linux")]
    {
        linux::run()
    }
    #[cfg(not(target_os = "linux"))]
    {
        ExitCode::SUCCESS
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use std::collections::BTreeMap;
    use std::process::ExitCode;
    use std::time::{Duration, Instant};

    use matchsticks_driver_station_lib::ffi::StopKey;
    use matchsticks_driver_station_lib::stop_keys::{
        linux_session_decision, RawKeyVerdict, X11Device, X11DeviceUse, X11Listener, X11_RAW_KEY_DEVICES,
    };
    use x11rb::connection::Connection;
    use x11rb::protocol::xinput::{
        self, ConnectionExt as _, HierarchyChange, HierarchyChangeData, HierarchyChangeDataAttachSlave,
        HierarchyChangeDataDetachSlave,
    };
    use x11rb::protocol::xproto;
    use x11rb::protocol::xtest::ConnectionExt as _;
    use x11rb::protocol::Event;
    use x11rb::rust_connection::RustConnection;

    /// 注入的键：Xvfb 默认键盘映射里的 Space、Return、BackSpace
    const PRESSES: [(u8, i32); 3] = [(65, StopKey::SPACE), (36, StopKey::ENTER), (22, StopKey::BACKSPACE)];
    /// 每个键按几次
    const TIMES: usize = 4;
    /// 事件收尾：这么久没有新事件就当发完了
    const QUIET: Duration = Duration::from_millis(400);
    const XVFB_KEYBOARD: &str = "Xvfb keyboard";
    const XTEST_KEYBOARD: &str = "Virtual core XTEST keyboard";

    /// 与生产的 `X11Listener::attach` 同一种错误类型。
    type Error = Box<dyn std::error::Error + Send + Sync>;

    /// 一条连接上的监听状态与计数。事件处理走生产的 X11Listener，这里只负责注入与数数。
    struct Harness {
        conn: RustConnection,
        listener: X11Listener,
        /// 服务器为注入的按键发来的原始按键事件数
        raw_events: usize,
        /// 其中被层级过滤丢掉的
        dropped: usize,
        /// 收到的层级变化事件数
        hierarchy_events: usize,
        /// 变成停机键上报的次数，按停机键分
        reported: BTreeMap<i32, usize>,
    }

    impl Harness {
        fn new(conn: RustConnection) -> Result<Self, Error> {
            let root = conn.setup().roots.first().map(|setup| setup.root).ok_or("no default screen")?;
            let listener = X11Listener::attach(&conn, root)?;
            Ok(Self { conn, listener, raw_events: 0, dropped: 0, hierarchy_events: 0, reported: BTreeMap::new() })
        }

        /// 层级表里的一条设备记录。
        fn device(&self, id: u16) -> Option<X11Device> {
            self.listener.hierarchy.get(id)
        }

        fn verdict(&self, id: u16) -> RawKeyVerdict {
            self.listener.hierarchy.raw_key_verdict(id)
        }

        /// 把队列里的事件全部交给监听处理，直到安静了 `QUIET` 这么久。
        fn drain(&mut self) -> Result<(), String> {
            let mut quiet_since = Instant::now();
            while quiet_since.elapsed() < QUIET {
                match self.conn.poll_for_event() {
                    Ok(Some(event)) => {
                        if let Event::XinputRawKeyPress(key) = &event {
                            self.raw_events += 1;
                            if self.verdict(key.deviceid) == RawKeyVerdict::Drop {
                                self.dropped += 1;
                            }
                        } else if matches!(event, Event::XinputHierarchy(_)) {
                            self.hierarchy_events += 1;
                        }
                        if let Some(stop_key) = self.listener.handle(&self.conn, &event)? {
                            *self.reported.entry(stop_key).or_default() += 1;
                        }
                        quiet_since = Instant::now();
                    }
                    Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                    Err(error) => return Err(error.to_string()),
                }
            }
            Ok(())
        }

        /// XTEST 假按键：按下、抬起（都等到服务器处理完）。只能从 XTEST 键盘注入。
        fn inject(&self, keycode: u8) -> Result<(), Error> {
            self.conn.xtest_fake_input(xproto::KEY_PRESS_EVENT, keycode, 0, 0, 0, 0, 0)?.check()?;
            std::thread::sleep(Duration::from_millis(10));
            self.conn.xtest_fake_input(xproto::KEY_RELEASE_EVENT, keycode, 0, 0, 0, 0, 0)?.check()?;
            Ok(())
        }

        /// 注入一轮：每个键按 `TIMES` 次。返回这一轮（上报的停机键数，收到的原始事件数，被丢的数）。
        fn press_round(&mut self) -> Result<(usize, usize, usize), Error> {
            let total = |reported: &BTreeMap<i32, usize>| reported.values().sum::<usize>();
            let before = (total(&self.reported), self.raw_events, self.dropped);
            for (keycode, _) in PRESSES {
                for _ in 0..TIMES {
                    self.inject(keycode)?;
                    std::thread::sleep(Duration::from_millis(20));
                }
            }
            self.drain()?;
            Ok((total(&self.reported) - before.0, self.raw_events - before.1, self.dropped - before.2))
        }

        fn reported(&self, stop_key: i32) -> usize {
            self.reported.get(&stop_key).copied().unwrap_or(0)
        }

        /// 把一条合成的原始按键事件（记在 `deviceid` 名下）交给生产的处理路径。
        fn synthetic_press(&mut self, deviceid: u16, keycode: u8) -> Result<Option<i32>, String> {
            let event = Event::XinputRawKeyPress(xinput::RawKeyPressEvent {
                deviceid,
                detail: u32::from(keycode),
                ..xinput::RawKeyPressEvent::default()
            });
            self.listener.handle(&self.conn, &event)
        }
    }

    /// 服务器报的设备表：(id, 用途, attachment, 名称)。
    type DeviceTable = Vec<(u16, X11DeviceUse, u16, String)>;

    fn devices(conn: &RustConnection) -> Result<DeviceTable, Error> {
        let reply = conn.xinput_xi_query_device(X11_RAW_KEY_DEVICES)?.reply()?;
        Ok(reply
            .infos
            .iter()
            .filter_map(|info| {
                Some((info.deviceid, X11DeviceUse::from_wire(u16::from(info.type_))?, info.attachment,
                      String::from_utf8_lossy(&info.name).into_owned()))
            })
            .collect())
    }

    /// 服务器拒绝（比如这台 X 服务器不让摘这个设备）时返回 Ok(false)。
    fn change_hierarchy(conn: &RustConnection, data: HierarchyChangeData) -> Result<bool, Error> {
        // len 以 4 字节为单位：2 字节类型 + 2 字节 len + 4 字节载荷 = 8 字节
        match conn.xinput_xi_change_hierarchy(&[HierarchyChange { len: 2, data }])?.check() {
            Ok(()) => Ok(true),
            Err(_) => Ok(false),
        }
    }

    fn skipped(reason: &str) -> ExitCode {
        println!("stop_keys_linux: skipped ({reason})");
        ExitCode::SUCCESS
    }

    /// 打印总结行，按失败数给退出码。
    fn finish(checks: usize, failures: usize) -> ExitCode {
        println!("stop_keys_linux: {} ({checks} checks, {failures} failures)",
                 if failures == 0 { "ALL PASS" } else { "FAILED" });
        if failures == 0 { ExitCode::SUCCESS } else { ExitCode::from(1) }
    }

    pub fn run() -> ExitCode {
        let mut checks = 0usize;
        let mut failures = 0usize;
        // 条件只求值一次；标签可以是字面量，也可以是 format! 的结果
        macro_rules! check {
            ($condition:expr, $label:expr) => {{
                let ok = $condition;
                checks += 1;
                println!("  {} {}", if ok { "PASS" } else { "FAIL" }, $label);
                if !ok {
                    failures += 1;
                }
            }};
        }
        // 没有 X 可连、或会话是 Wayland：监听本身就不工作（如实报 notSupported），这里没什么可验的
        if let Err(reason) = linux_session_decision(
            std::env::var("XDG_SESSION_TYPE").ok().as_deref(),
            std::env::var("WAYLAND_DISPLAY").ok().as_deref(),
            std::env::var("DISPLAY").ok().as_deref(),
        ) {
            return skipped(&format!("no X11 session: {reason}"));
        }
        if std::env::var("MDS_TEST_X11_XVFB").ok().as_deref() != Some("1") {
            return skipped(
                "MDS_TEST_X11_XVFB=1 is not set: this test injects Space / Return / BackSpace and only does so on a private Xvfb",
            );
        }
        let (conn, _screen) = match x11rb::connect(None) {
            Ok(connected) => connected,
            Err(error) => return skipped(&format!("cannot connect to the X server: {error}")),
        };
        let extensions = conn
            .xinput_xi_query_version(2, 0)
            .map_err(|error| error.to_string())
            .and_then(|cookie| cookie.reply().map_err(|error| error.to_string()))
            .and_then(|_| conn.xtest_get_version(2, 2).map_err(|error| error.to_string()))
            .and_then(|cookie| cookie.reply().map_err(|error| error.to_string()));
        if let Err(error) = extensions {
            return skipped(&format!("no XInput2 or no XTEST: {error}"));
        }
        let table = match devices(&conn) {
            Ok(table) => table,
            Err(error) => return skipped(&format!("XIQueryDevice failed: {error}")),
        };
        println!("  服务器设备表（XIQueryDevice）：");
        for (id, usage, attachment, name) in &table {
            println!("    id={id} use={usage:?} attachment={attachment} name={name:?}");
        }
        // 护栏的第二道：注入的是真按键，只许在长得像 Xvfb 的服务器上做
        if !table.iter().any(|(.., name)| name == XVFB_KEYBOARD) {
            return skipped("the X server does not look like Xvfb (no \"Xvfb keyboard\" device); refusing to inject keys");
        }

        let mut harness = match Harness::new(conn) {
            Ok(harness) => harness,
            Err(error) => {
                println!("stop_keys_linux: FAILED (监听起不来：{error})");
                return ExitCode::from(1);
            }
        };
        let named = |name: &str| table.iter().find(|(.., device_name)| device_name == name).map(|(id, ..)| *id);
        let master_keyboard = named("Virtual core keyboard");
        let xtest_keyboard = named(XTEST_KEYBOARD);
        let floatable = named(XVFB_KEYBOARD);
        check!(master_keyboard.is_some_and(|id| harness.device(id).is_some_and(|device| device.usage == X11DeviceUse::MasterKeyboard)),
              format!("层级表里有主键盘（id={master_keyboard:?}）"));
        check!(matches!((master_keyboard, xtest_keyboard), (Some(master), Some(slave))
                   if harness.device(slave)
                       == Some(X11Device { id: slave, usage: X11DeviceUse::SlaveKeyboard, attachment: master })),
              format!("XTEST 从键盘（id={xtest_keyboard:?}）挂在主键盘上：它那份要丢"));

        // ① 双发消除：每次物理按键只上报一条停机键
        let pressed = PRESSES.len() * TIMES;
        let round = match harness.press_round() {
            Ok(round) => round,
            Err(error) => {
                println!("stop_keys_linux: FAILED（注入或处理事件出错：{error}）");
                return ExitCode::from(1);
            }
        };
        println!("  第一轮：注入 {pressed} 次按键，服务器发来 {} 条原始事件（其中 {} 条被丢），上报 {} 次停机键 {:?}",
                 round.1, round.2, round.0, harness.reported);
        check!(round.1 == 2 * pressed,
              format!("服务器为每次按键各发了一条从设备事件与一条主设备事件（实测 {} 条，应为 {}）：双发消除得有双发可消",
                      round.1, 2 * pressed));
        check!(round.0 == pressed, format!("每次物理按键只上报一条停机键（实测 {} 条，应为 {pressed}）", round.0));
        check!(PRESSES.iter().all(|(_, stop_key)| harness.reported(*stop_key) == TIMES),
              format!("三个停机键各上报 {TIMES} 次：{:?}", harness.reported));

        // ② 摘下键盘：收到层级变化，设备表换新，它那份改为上报
        let Some(floatable) = floatable else {
            println!("  （没有可摘的 {XVFB_KEYBOARD:?}：层级变化那一段没有验）");
            return finish(checks, failures);
        };
        let detach = HierarchyChangeData::DetachSlave(HierarchyChangeDataDetachSlave { deviceid: floatable });
        let detached = match change_hierarchy(&harness.conn, detach) {
            Ok(detached) => detached,
            Err(error) => {
                println!("stop_keys_linux: FAILED（XIChangeHierarchy 出错：{error}）");
                return ExitCode::from(1);
            }
        };
        if let Err(error) = harness.drain() {
            println!("stop_keys_linux: FAILED（处理事件出错：{error}）");
            return ExitCode::from(1);
        }
        check!(detached, format!("把 {XVFB_KEYBOARD:?}（id={floatable}）从主键盘上摘下来"));
        check!(harness.hierarchy_events >= 1, format!("摘下设备后收到 XI_HierarchyChanged（实测 {} 条）", harness.hierarchy_events));
        check!(harness.device(floatable).is_some_and(|device| device.usage == X11DeviceUse::FloatingSlave),
              format!("层级表换新：它现在是浮动从设备（实际 {:?}）", harness.device(floatable)));
        check!(harness.verdict(floatable) == RawKeyVerdict::Report,
              "浮动键盘没有主设备替它出那份事件：它那份原始按键改为上报");
        check!(xtest_keyboard.is_some_and(|id| harness.verdict(id) == RawKeyVerdict::Drop)
                  && master_keyboard.is_some_and(|id| harness.verdict(id) == RawKeyVerdict::Report),
              "其他设备的判定不变：XTEST 从键盘那份照旧丢、主键盘那份照旧上报");
        // ③ 合成事件：Xvfb 上浮动设备发不出真按键，用一条记在它名下的合成事件走生产的处理路径
        match harness.synthetic_press(floatable, 65) {
            Ok(Some(StopKey::SPACE)) => {
                check!(true, "合成事件：记在这个浮动键盘名下的 Space 经生产路径上报为停机键")
            }
            Ok(other) => check!(false, format!("合成事件：记在浮动键盘名下的 Space 应当上报（实际 {other:?}）")),
            Err(error) => check!(false, format!("合成事件处理出错：{error}")),
        }
        let round = match harness.press_round() {
            Ok(round) => round,
            Err(error) => {
                println!("stop_keys_linux: FAILED（注入或处理事件出错：{error}）");
                return ExitCode::from(1);
            }
        };
        println!("  有键盘浮动时：注入 {pressed} 次按键，服务器发来 {} 条原始事件（其中 {} 条被丢），上报 {} 次",
                 round.1, round.2, round.0);
        check!(round.0 == pressed, format!("有键盘浮动时，每次按键仍只上报一条停机键（实测 {} 条，应为 {pressed}）", round.0));

        // 挂回去：又变回「丢」
        let Some(master) = master_keyboard else {
            println!("stop_keys_linux: FAILED（找不到主键盘）");
            return ExitCode::from(1);
        };
        let attach = HierarchyChangeData::AttachSlave(HierarchyChangeDataAttachSlave { deviceid: floatable, master });
        let reattached = match change_hierarchy(&harness.conn, attach) {
            Ok(reattached) => reattached,
            Err(error) => {
                println!("stop_keys_linux: FAILED（XIChangeHierarchy 出错：{error}）");
                return ExitCode::from(1);
            }
        };
        if let Err(error) = harness.drain() {
            println!("stop_keys_linux: FAILED（处理事件出错：{error}）");
            return ExitCode::from(1);
        }
        check!(reattached, format!("把 {XVFB_KEYBOARD:?}（id={floatable}）挂回主键盘"));
        check!(harness.device(floatable)
                  == Some(X11Device { id: floatable, usage: X11DeviceUse::SlaveKeyboard, attachment: master }),
              "层级表换新：它又挂回主键盘，那份原始按键重新由主键盘上报");
        check!(harness.synthetic_press(floatable, 65).ok().flatten().is_none(),
              "合成事件：记在它名下的 Space 不再单独上报（主键盘那份会上报）");

        finish(checks, failures)
    }
}
