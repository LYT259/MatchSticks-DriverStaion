//! Linux 生命周期监视的端到端用例（ADR-0021），自带 main 而不用 libtest。
//!
//! login1 的两条订阅规则在真机器上只有 logind 自己会发信号，平时验不了「规则写得对不对」：匹配规则写错时
//! AddMatch 照样成功，监视器还报「已启用」（Issue #173）。这个用例在一条**私有**的 dbus-daemon 上冒充 logind
//! 与屏保发信号，看监视器收不收得到。私有总线由测试自己起（`dbus-daemon --session`），
//! `DBUS_SYSTEM_BUS_ADDRESS` / `DBUS_SESSION_BUS_ADDRESS` 只在本进程内指过去：不往机器上真正的系统总线与
//! 会话总线发任何东西。
//!
//! 两层验证：
//!   ① 总线层：真 daemon 按匹配规则投递。login1 会话的 LockedHint / Active、PrepareForSleep、屏保 ActiveChanged
//!      必须到达；消息体首参不是 `org.freedesktop.login1.Session` 的、发信方不是 `org.freedesktop.login1` 的不得到达。
//!   ② 处理器层：直接喂消息。首参（被改的接口名）不是 `org.freedesktop.login1.Session` 就不算边界——匹配规则
//!      筛过一遍，这里是第二道。
//!   ③ 系统总线上没有 logind（Issue #185）：四条规则照样订阅得上，监视器却必须报不可用。落点是进程级的，一个进程
//!      只能装一次监视器，所以这一幕由本测试再起一份自己、带 `--without-logind` 来跑。
//!
//! 运行：cargo test --test lifecycle_linux。非 Linux、或缺 dbus-daemon 时打印 skipped 并以 0 退出。

fn main() -> std::process::ExitCode {
    if !cfg!(target_os = "linux") {
        println!("lifecycle_linux: skipped (not Linux)");
        return std::process::ExitCode::SUCCESS;
    }
    #[cfg(target_os = "linux")]
    {
        // 「系统总线上没有 logind」那一幕在子进程里跑，见文件头的 ③
        if std::env::args().nth(1).as_deref() == Some("--without-logind") {
            linux::run_without_logind()
        } else {
            linux::run()
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        std::process::ExitCode::SUCCESS
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use std::collections::HashMap;
    use std::io::{BufRead, BufReader, ErrorKind};
    use std::process::{Child, Command, ExitCode, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use matchsticks_driver_station_lib::ffi::{Lifecycle, LifecycleMonitor};
    use matchsticks_driver_station_lib::lifecycle;
    use zbus::message::Message;
    use zbus::zvariant::Value;
    use zbus::Connection;

    /// 一条 `PropertiesChanged` 里变化的属性。
    type Changes = HashMap<String, Value<'static>>;

    const LOGIN1: &str = "org.freedesktop.login1";
    const SESSION: &str = "org.freedesktop.login1.Session";
    const SESSION_PATH: &str = "/org/freedesktop/login1/session/c1";
    /// 等一条「该到」的信号：私有本机总线上是毫秒级到的
    const ARRIVE: Duration = Duration::from_millis(2_000);
    /// 等一条「不该到」的信号：这么久还没到才算没到
    const SILENCE: Duration = Duration::from_millis(400);

    /// 测试自己起的私有 dbus-daemon。本进程正常返回或 panic 时都会被结束（用 ExitCode 而不是 process::exit：
    /// 后者不跑 Drop，会把 daemon 留在机器上）。
    struct PrivateBus {
        child: Child,
        socket: std::path::PathBuf,
    }

    /// 起不来时的原因：`NotFound` = 这台机器没装 dbus-daemon（跳过），其余算失败。
    enum BusStart {
        Running(PrivateBus, String),
        NotInstalled(String),
        Failed(String),
    }

    impl PrivateBus {
        fn start() -> BusStart {
            let socket = std::env::temp_dir().join(format!("matchsticks-lifecycle-test-{}.sock", std::process::id()));
            let address = format!("unix:path={}", socket.display());
            let mut child = match Command::new("dbus-daemon")
                .args(["--session", "--nofork", "--print-address=1", &format!("--address={address}")])
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(child) => child,
                Err(error) if error.kind() == ErrorKind::NotFound => return BusStart::NotInstalled(error.to_string()),
                Err(error) => return BusStart::Failed(format!("spawn dbus-daemon: {error}")),
            };
            // daemon 开始监听后把地址打到 stdout（第一行）；起不来就退出、管道关掉
            let mut first_line = String::new();
            let printed = BufReader::new(child.stdout.take().expect("piped stdout")).read_line(&mut first_line);
            let announced = first_line.trim().to_string();
            let listening = matches!(printed, Ok(bytes) if bytes > 0) && announced.starts_with("unix:");
            if !listening {
                let _ = child.kill();
                let _ = child.wait();
                let _ = std::fs::remove_file(&socket);
                return BusStart::Failed(format!(
                    "dbus-daemon 没有报出监听地址（stdout 第一行 {announced:?}，读取结果 {printed:?}）"));
            }
            BusStart::Running(PrivateBus { child, socket }, announced)
        }
    }

    impl Drop for PrivateBus {
        fn drop(&mut self) {
            // 先 TERM：daemon 自己收尾并摘掉套接字文件；两秒内没退再 KILL，最后兜底删套接字文件
            let pid = i32::try_from(self.child.id()).unwrap_or(i32::MAX);
            unsafe { libc::kill(pid, libc::SIGTERM) };
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                match self.child.try_wait() {
                    Ok(Some(_)) | Err(_) => break,
                    Ok(None) => std::thread::sleep(Duration::from_millis(20)),
                }
            }
            let _ = self.child.kill();
            let _ = self.child.wait();
            let _ = std::fs::remove_file(&self.socket);
        }
    }

    fn changes(pairs: &[(&str, Value<'static>)]) -> Changes {
        pairs.iter().map(|(name, value)| (name.to_string(), value.clone())).collect()
    }

    fn emit_login1(emitter: &Connection, path: &str, interface: &str, member: &str,
                   body: &(impl serde::Serialize + zbus::zvariant::DynamicType)) {
        zbus::block_on(emitter.emit_signal(None::<&str>, path, interface, member, body))
            .unwrap_or_else(|error| panic!("emit {interface}.{member}: {error}"));
    }

    /// 标准的属性变更信号：`PropertiesChanged(接口名, 变了的属性, 失效的属性)`，发在 org.freedesktop.DBus.Properties 上。
    fn emit_properties_changed(emitter: &Connection, changed_interface: &str, changed: Changes) {
        emit_login1(emitter, SESSION_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                    &(changed_interface.to_string(), changed, Vec::<String>::new()));
    }

    fn properties_changed_message(changed_interface: &str, changed: Changes) -> Message {
        Message::signal(SESSION_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged")
            .and_then(|builder| builder.build(&(changed_interface.to_string(), changed, Vec::<String>::new())))
            .unwrap_or_else(|error| panic!("build PropertiesChanged message: {error}"))
    }

    /// 落点记下的边界原因（按到达顺序）。
    type Fired = Arc<Mutex<Vec<i32>>>;

    fn count(fired: &Fired, reason: i32) -> usize {
        fired.lock().expect("fired").iter().filter(|seen| **seen == reason).count()
    }

    fn wait_for(fired: &Fired, reason: i32, at_least: usize) -> bool {
        let deadline = Instant::now() + ARRIVE;
        while count(fired, reason) < at_least {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        true
    }

    fn stays_silent(fired: &Fired, baseline: usize) -> bool {
        std::thread::sleep(SILENCE);
        fired.lock().expect("fired").len() == baseline
    }

    /// 起私有总线。起不来时按文件头的约定直接给出退出码：没装 dbus-daemon 算跳过，其余算失败。
    fn private_bus_or_exit(scene: &str) -> Result<(PrivateBus, String), ExitCode> {
        match PrivateBus::start() {
            BusStart::Running(bus, address) => Ok((bus, address)),
            BusStart::NotInstalled(error) => {
                println!("lifecycle_linux{scene}: skipped (dbus-daemon is not installed: {error})");
                Err(ExitCode::SUCCESS)
            }
            BusStart::Failed(error) => {
                println!("lifecycle_linux{scene}: FAILED (私有 dbus-daemon 起不来：{error})");
                Err(ExitCode::from(1))
            }
        }
    }

    fn lifecycle_threads() -> Vec<String> {
        let mut names = Vec::new();
        for entry in std::fs::read_dir("/proc/self/task").expect("read /proc/self/task") {
            let entry = entry.expect("read lifecycle thread entry");
            if let Ok(name) = std::fs::read_to_string(entry.path().join("comm")) {
                let name = name.trim().to_string();
                if name.starts_with("ds-lifecycle") {
                    names.push(name);
                }
            }
        }
        names.sort();
        names
    }

    fn wait_for_lifecycle_threads_exit() -> Vec<String> {
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut names = lifecycle_threads();
        while !names.is_empty() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
            names = lifecycle_threads();
        }
        names
    }

    /// 系统总线上没有 logind 的主人：只报一次不可用，而且协调线程在返回前不留下 watcher（#185 / #210）。
    /// 四条规则照样订阅得上——AddMatch 不要求规则里的知名名有主人——但睡眠 / 锁屏 / 切换用户没有任何信号源。
    /// 旧实现先留下四条 watcher，再绕过账本直报不可用；关闭总线时 watcher 退出会再报一次。
    pub fn run_without_logind() -> ExitCode {
        let (bus, address) = match private_bus_or_exit(" (--without-logind)") {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        // 只在本进程内；这条总线上谁也不占 org.freedesktop.login1
        std::env::set_var("DBUS_SYSTEM_BUS_ADDRESS", &address);
        std::env::set_var("DBUS_SESSION_BUS_ADDRESS", &address);
        let fired: Fired = Arc::new(Mutex::new(Vec::new()));
        let sink = {
            let fired = fired.clone();
            Arc::new(move |reason: i32| fired.lock().expect("fired").push(reason))
        };
        let monitor_states: Arc<Mutex<Vec<i32>>> = Arc::new(Mutex::new(Vec::new()));
        let monitor = {
            let states = monitor_states.clone();
            Arc::new(move |state: i32| states.lock().expect("monitor states").push(state))
        };
        lifecycle::install_with(sink, monitor);
        let deadline = Instant::now() + Duration::from_secs(12);
        while monitor_states.lock().expect("monitor states").is_empty() {
            if Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        std::thread::sleep(SILENCE);
        let states_before = monitor_states.lock().expect("monitor states").clone();
        let threads_before = wait_for_lifecycle_threads_exit();
        drop(bus);
        let threads_after = wait_for_lifecycle_threads_exit();
        std::thread::sleep(SILENCE);
        let states_after = monitor_states.lock().expect("monitor states").clone();
        let ok = states_before == vec![LifecycleMonitor::UNAVAILABLE]
            && states_after == vec![LifecycleMonitor::UNAVAILABLE]
            && threads_before.is_empty()
            && threads_after.is_empty();
        println!("  {} 无 logind：一次性 UNAVAILABLE，协调线程与 watcher 均退出（总线关闭前状态 {states_before:?}、线程 {threads_before:?}；关闭后状态 {states_after:?}、线程 {threads_after:?}）",
                 if ok { "PASS" } else { "FAIL" });
        if ok { ExitCode::SUCCESS } else { ExitCode::from(1) }
    }

    pub fn run() -> ExitCode {
        let mut checks = 0usize;
        let mut failures = 0usize;
        let mut check = |ok: bool, label: String| {
            checks += 1;
            println!("  {} {label}", if ok { "PASS" } else { "FAIL" });
            if !ok {
                failures += 1;
            }
        };

        let (bus, address) = match private_bus_or_exit("") {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        // 只在本进程内：之后 zbus 的「系统总线」「会话总线」都是这条私有总线
        std::env::set_var("DBUS_SYSTEM_BUS_ADDRESS", &address);
        std::env::set_var("DBUS_SESSION_BUS_ADDRESS", &address);
        println!("  私有总线：{address}");

        // 冒充 logind 的那条连接先占好名字：匹配规则里的 sender='org.freedesktop.login1' 在订阅时解析到它的唯一名
        let emitter = zbus::block_on(Connection::session()).expect("connect to the private bus");
        zbus::block_on(emitter.request_name(LOGIN1)).expect("own org.freedesktop.login1 on the private bus");
        // 没有知名名的一条连接：用来验发信方不是 logind 的信号不投递
        let stranger = zbus::block_on(Connection::session()).expect("connect to the private bus");

        let fired: Fired = Arc::new(Mutex::new(Vec::new()));
        let sink = {
            let fired = fired.clone();
            Arc::new(move |reason: i32| fired.lock().expect("fired").push(reason))
        };
        let monitor_states: Arc<Mutex<Vec<i32>>> = Arc::new(Mutex::new(Vec::new()));
        let monitor = {
            let states = monitor_states.clone();
            Arc::new(move |state: i32| states.lock().expect("monitor states").push(state))
        };
        lifecycle::install_with(sink, monitor);
        // 四条订阅各在自己的线程上连总线；全部起来后上报可用
        let deadline = Instant::now() + Duration::from_secs(12);
        while monitor_states.lock().expect("monitor states").last() != Some(&LifecycleMonitor::ACTIVE) {
            if Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let states = monitor_states.lock().expect("monitor states").clone();
        check(states.last() == Some(&LifecycleMonitor::ACTIVE),
              format!("四条订阅都连上了私有总线：监视器上报可用（实际上报序列 {states:?}，0 = 可用、1 = 不可用）"));

        // ① 总线层：真 daemon 按匹配规则投递
        emit_properties_changed(&emitter, SESSION, changes(&[("LockedHint", Value::Bool(true))]));
        check(wait_for(&fired, Lifecycle::SCREEN_LOCKED, 1),
              "login1 Session 的 PropertiesChanged{{LockedHint=true}} → screenLocked（锁屏）".to_string());

        emit_properties_changed(&emitter, SESSION, changes(&[("Active", Value::Bool(false))]));
        check(wait_for(&fired, Lifecycle::USER_SWITCH, 1),
              "login1 Session 的 PropertiesChanged{{Active=false}} → userSwitch（切换用户）".to_string());

        let baseline = fired.lock().expect("fired").len();
        emit_properties_changed(&emitter, SESSION, changes(&[("LockedHint", Value::Bool(false))]));
        check(stays_silent(&fired, baseline), "解锁（LockedHint=false）不触发失能".to_string());

        emit_login1(&emitter, "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "PrepareForSleep", &true);
        check(wait_for(&fired, Lifecycle::SYSTEM_SLEEP, 1), "logind PrepareForSleep(true) → systemSleep".to_string());
        let baseline = fired.lock().expect("fired").len();
        emit_login1(&emitter, "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "PrepareForSleep", &false);
        check(stays_silent(&fired, baseline), "唤醒（PrepareForSleep=false）不触发失能".to_string());

        let locked_before = count(&fired, Lifecycle::SCREEN_LOCKED);
        emit_login1(&emitter, "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver", "ActiveChanged", &true);
        check(wait_for(&fired, Lifecycle::SCREEN_LOCKED, locked_before + 1),
              "屏保 ActiveChanged(true) → screenLocked".to_string());
        let baseline = fired.lock().expect("fired").len();
        emit_login1(&emitter, "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver", "ActiveChanged", &false);
        check(stays_silent(&fired, baseline), "屏保解除（ActiveChanged=false）不触发失能".to_string());

        // 首参不是会话接口：别的 login1 对象的属性变化不是会话边界，不得投递
        let baseline = fired.lock().expect("fired").len();
        emit_properties_changed(&emitter, "org.freedesktop.login1.User", changes(&[("LockedHint", Value::Bool(true))]));
        check(stays_silent(&fired, baseline),
              "PropertiesChanged 的接口名是 org.freedesktop.login1.User：不投递（arg0 不匹配）".to_string());

        // 发信方不是 logind：总线上谁都能发 PropertiesChanged，只有 logind 那份可信
        emit_properties_changed(&stranger, SESSION, changes(&[("LockedHint", Value::Bool(true))]));
        check(stays_silent(&fired, baseline),
              "同一个信号、发信方不是 org.freedesktop.login1：不投递（sender 不匹配）".to_string());

        // ② 处理器层：直接喂消息（私有总线只往这条订阅送首参是会话接口的信号，第二道过滤只能这样验）
        let decided = |changed_interface: &str, changed: Changes| {
            lifecycle::handle_session_properties(&properties_changed_message(changed_interface, changed))
        };
        let shown = |answer: Option<i32>| match answer {
            Some(Lifecycle::SCREEN_LOCKED) => "Some(SCREEN_LOCKED)".to_string(),
            Some(Lifecycle::USER_SWITCH) => "Some(USER_SWITCH)".to_string(),
            Some(other) => format!("Some({other})"),
            None => "None".to_string(),
        };
        check(decided(SESSION, changes(&[("LockedHint", Value::Bool(true))])) == Some(Lifecycle::SCREEN_LOCKED),
              "处理器：会话接口的 LockedHint=true → screenLocked".to_string());
        check(decided(SESSION, changes(&[("Active", Value::Bool(false))])) == Some(Lifecycle::USER_SWITCH),
              "处理器：会话接口的 Active=false → userSwitch".to_string());
        check(decided(SESSION, changes(&[("LockedHint", Value::Bool(false))])).is_none()
                  && decided(SESSION, changes(&[])).is_none(),
              "处理器：会话接口的解锁与空变更都不算边界".to_string());
        for (other_interface, pairs) in [
            ("org.freedesktop.login1.User", changes(&[("LockedHint", Value::Bool(true))])),
            ("org.freedesktop.login1.Seat", changes(&[("Active", Value::Bool(false))])),
            ("", changes(&[("LockedHint", Value::Bool(true))])),
            ("org.freedesktop.login1.Session.Foo", changes(&[("LockedHint", Value::Bool(true))])),
        ] {
            let answer = decided(other_interface, pairs);
            check(answer.is_none(),
                  format!("处理器：接口名是 {other_interface:?} 的属性变化不触发（实际 {}）", shown(answer)));
        }

        // ③ 系统总线上没有 logind：在子进程里跑（落点是进程级的，本进程已经装过监视器）。子进程自己打印 PASS / FAIL / skipped
        let child = Command::new(std::env::current_exe().expect("path of this test executable"))
            .arg("--without-logind")
            .stderr(Stdio::inherit())
            .output()
            .expect("spawn the without-logind scenario");
        for line in String::from_utf8_lossy(&child.stdout).lines() {
            println!("{line}");
        }
        check(child.status.success(),
              format!("系统总线上没有 org.freedesktop.login1 的主人：监视器上报不可用（子进程退出码 {:?}）", child.status.code()));

        drop(bus);
        println!("lifecycle_linux: {} ({checks} checks, {failures} failures)",
                 if failures == 0 { "ALL PASS" } else { "FAILED" });
        if failures == 0 { ExitCode::SUCCESS } else { ExitCode::from(1) }
    }
}
