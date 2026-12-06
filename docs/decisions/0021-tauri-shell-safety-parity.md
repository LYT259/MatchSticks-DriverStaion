# ADR-0021：Tauri 壳安全对等（后端强制、壳层只观察、UI 线程心跳）

- 状态：已接受（Accepted）
- 日期：2026-12-06
- 关系：把 [ADR-0014](0014-global-stop-shortcuts.md)、[ADR-0015](0015-effective-control-safety-contract.md)、[ADR-0016](0016-auto-sim-loopback-and-probe-session.md)、[ADR-0018](0018-explicit-empty-slots-remote-estop-and-practice-gate.md) 在原生 macOS 应用上落地的安全基线扩展到 `Sources/DSCoreFFI` 与 `app/src-tauri`（Tauri 壳，ADR-0010）。不放宽任何门禁。
- 范围约束：全项目界面只由 Antigravity 修改。本决策不改 `app/web/` 与任何 SwiftUI 视图；界面要做的事列在「对界面的要求」里交接。
- 编号核查：新建时 `beta` 上是 `0017`–`0019`，最初取 `0020`。合入前同一天的 PR #141（联机房间传输层与局域网发现）先合入并占用了 `0020`，本条随之改为 `0021`，全部分支引用同步更新。

## 背景

2026-12-05 的源码安全审计把「Tauri 壳未达到原生安全基线」列为最后一项 P0。缺口都在同一边：安全判断只存在于原生应用，壳层要么没有，要么只靠前端按钮的 `disabled`。

- 泵线程（后台 `ds-core-pump`）替前端打心跳。看门狗量的是「后台线程活着」，不是「界面线程活着」；界面卡死时机器人照常使能。
- 全局停机键没有实现，界面却写着可用。没有「就绪」这个概念，未就绪时也不拦使能。
- 运行态配置锁、维护操作锁、机器人回传急停的当帧处置、Practice 启动门禁、安全停机时中止 Practice、关窗 / 睡眠 / 锁屏失能，壳层一概没有。
- `tauri.conf.json` 的 `csp` 为 `null`；冒烟可以指向任意主机。
- 手柄槽的线上数组可变长，机器人侧留着拔线前的最后一帧。

## 决策

### 1. 安全判断只在后端做一次

`Sources/DSCoreFFI/CoreBridge.swift` 是唯一裁决处，界面与壳层都只是调用方。

- 完整 `SafetyGate`，顺序与 `SafetyGate.evaluateEnable` 相同：远端急停 → 本地急停 → 未连接 → 看门狗 → 全局停机就绪。被拒时写出真实原因（`enableRefusal`），按钮禁用态与提示文字读同一个来源。
- 运行态配置锁与维护操作锁在后端强制：已使能或 Practice 进行中时，`ds_core_configure` 与 `ds_core_request` 返回 `-3`，与界面是否禁用按钮无关。改模式先失能，同一次请求里绝不重新使能（`enableRefused = "modeChanged"`）。
- 机器人回传急停、链路丢失、看门狗触发、自动失能都在同一帧处置：失能、中止 Practice、手柄归零、立即补发失能帧（`DSClient.sendDisableNow()`）。失能帧不占着桥接锁发，也不在控制环队列上同步发。
- Practice 启动与 Enable 走同一道门，并额外要求当前空闲。

### 2. 心跳只能来自 UI 线程

`ds_core_heartbeat` 只有一个调用者：壳层注入脚本里的 `core_heartbeat` 命令，没有 shell 线程调用它（源码守卫盯着）。

- 泵线程每 20 ms 让 webview 在 UI 线程上执行一次 `__MDS_UI_BEAT__(state)`。UI 线程卡住时这条消息排队不执行，心跳停发；看门狗（0.2 s）触发后失能、置 `watchdogTripped`、闩上 `awaitingUpperDisabled`（界面恢复后不自动重新使能）、中止 Practice。
- 实现过程中探针抓到一个缺陷：泵线程「戳 UI 线程」的开关默认关闭（`derive(Default)`），正常路径上没有任何人打心跳，真实应用会永远使能不了（方向是从紧的，但功能是坏的）。修复后开关语义反过来（`smoke_plays_frontend`，默认 false = 戳），由行为测试与源码守卫盯着。

### 3. 全局停机键只观察，不注册热键

不使用 `tauri-plugin-global-shortcut`，也不调用 `RegisterHotKey`：系统级热键注册会全局吞掉空格和回车。三个平台都只读事件流，事件原样放行，只认 Space、Return、Backspace 三个键码。

| 平台 | 手段 | 「就绪」的证据 |
| --- | --- | --- |
| macOS | `CGEventTapCreate`（session tap，`kCGEventTapOptionListenOnly`）+ 输入监控权限 + `IsSecureEventInputEnabled` | 有权限、安全输入未打开、监听循环 2 秒内还在转 |
| Windows | `SetWindowsHookExW(WH_KEYBOARD_LL)`，回调里总是 `CallNextHookEx` | 钩子句柄有效，且本线程消息泵 2 秒内处理过探测消息 |
| Linux（X11） | XInput2 `RAW_KEY_PRESS`，root 窗口上被动接收，不抓键 | X 连接可用且事件已选定 |
| Linux（Wayland） | 没有全局只读观察手段 | 恒不就绪（`notSupported`） |

Linux 上只有会话明示是 X11 才监听：`XDG_SESSION_TYPE=wayland`、或设了 `WAYLAND_DISPLAY` 而没有明示 X11、或根本没有 `DISPLAY`，一律上报 `notSupported`。原因是 XWayland 陷阱：Wayland 会话里 `DISPLAY` 也在，连得上，但 XWayland 只看得到 X 客户端的按键，连上不代表全局。这条判定抽成纯函数，判定表在每个平台上都测。

就绪状态经 `ds_core_set_global_stop_state` 报给后端。未就绪时后端拒绝使能（`globalStopUnavailable`）；唯一例外是 ADR-0016 的回环探针会话（`stopGateExempt = true`，状态里如实写出）。空闲时后端忽略「别的应用里的停机键」。

这里有一处与原生基线不同、需要明说的取舍：原生 macOS 应用在全局急停监听未就绪时同样拒绝使能，所以两边一致；但 Tauri 版在 Wayland 桌面上因此完全不能使能真实机器人。如果这不可接受，出路不是放松门禁，而是给 Wayland 补上合规的输入观察途径。

### 4. 前台停机键与使能和弦由壳层注入脚本处理

`app/src-tauri/src/shell_bridge.js` 在 document start 注入主窗口，不包含任何界面元素，也不用定时器。

- Space 急停、Return / Enter 失能、Backspace A-Stop（仅自动阶段）。判定表与原生 `SafetyShortcut.action` 逐项一致：384 组「是否驾驶中 × 来源 × 输入框焦点 × Command 修饰 × 三个键」对照。
- `[` + `]` + `\` 同时按下 = 使能；`Esc` + `I` = 清急停。
- 驾驶中（已使能或 Practice 进行中），停机键与 `Esc + I` 不受输入框焦点影响：在设置里输入队号时按空格照样急停。

**与任务字面要求的一处偏离**：使能和弦在输入框聚焦时不生效。原生应用就是这样，理由不变：在输入框里打 `[`、`]` 必须照常出字，绝不能让机器人使能。停机方向照常生效。

### 5. 急停不复位

E-Stop 锁存后，再按急停、再发 `estop = true`、再收到的急停意图都不会清掉它。复位只走独立入口 `ds_core_clear_estop`（界面上的独立控件，或 `Esc + I`）。

### 6. 手柄恒为 6 槽

空槽下发中性数据与 `type = -1` 的空描述符（ADR-0018）。状态里的 `joystickCount` 仍是真实手柄数，不是 6。

### 7. 生命周期边界失能

退出（`ExitRequested` / `Exit`）、主窗口关闭（`CloseRequested` / `Destroyed`，只认 `main` 窗口）、睡眠、熄屏、锁屏、切换用户，一律 `ds_core_lifecycle_disable`：失能、中止 Practice、手柄归零、补发失能帧。醒来、解锁都不恢复使能。

平台来源都是系统通知，不轮询：

- macOS：NSWorkspace 的 willSleep / screensDidSleep / sessionDidResignActive，loginwindow 的 `com.apple.screenIsLocked` 分布式通知，IOKit 的系统睡眠通知。
- Windows：主窗口子类化，`WM_POWERBROADCAST(PBT_APMSUSPEND)` 与 `WM_WTSSESSION_CHANGE`。
- Linux：D-Bus，logind 的 `PrepareForSleep`、login1 Session 的 `LockedHint` / `Active`、`org.freedesktop.ScreenSaver` 与 `org.gnome.ScreenSaver` 的 `ActiveChanged`。

监视器是否真的在工作写进状态（`lifecycleMonitor`），不假设注册成功等于在工作。macOS 上另用 `NSActivityUserInitiated` 关闭 App Nap，与原生应用同一目的：后台节流会让前端心跳变慢。

### 8. 严格 CSP

生产 CSP 为 `default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data: blob: asset: http://asset.localhost; font-src 'self' data:; connect-src 'self' ipc: http://ipc.localhost; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'`。开发态另设 `devCsp`（Vite 需要 `unsafe-inline` 与本机 5173 端口）。

### 9. 冒烟只许回环

`MDS_SMOKE_HOST` 不是 `127.0.0.0/8`、`::1`、`localhost` 时，冒烟在 `configure` 之前以退出码 2 退出。带前导零、端口、方括号、IPv4 映射地址、首尾空格的写法一律不认。

## 依赖与许可

| crate | 版本 | 许可 | 用途 | 是否本次新增到 `Cargo.lock` |
| --- | --- | --- | --- | --- |
| `windows-sys` | 0.61 | MIT OR Apache-2.0 | 低级键盘钩子、窗口子类化、会话通知的 Windows API 声明 | 否（Tauri 的传递依赖，提升为直接依赖） |
| `zbus` | 5.19.0 | MIT | D-Bus：logind、login1 Session、ScreenSaver | 否（同上） |
| `futures-core` | 0.3.34 | MIT OR Apache-2.0 | `Stream` trait：`zbus` 的 `MessageStream` 只实现它（标准库的 `std::stream::Stream` 还没稳定） | 否（同上） |
| `x11rb`、`x11rb-protocol`、`as-raw-xcb-connection` | 0.13.2 / 0.13.2 / 1.0.1 | MIT OR Apache-2.0 | X11 协议与 XInput2 原始按键事件 | 是 |
| `gethostname` | 1.1.0 | Apache-2.0 | `zbus` 的依赖 | 是 |
| `libloading` | 0.9.1 | ISC | `x11rb` 的 `dl-libxcb`：运行时 `dlopen`，没有 X 的机器照常启动 | 是 |

没有 GPL、LGPL、AGPL 组件。没有引入任何 Tauri 插件。全部是操作系统原生接口或协议客户端库，理由是「只读观察」没有现成插件可用的同时又不碰红线。

## 已知边界

以下各项都如实上报，不假装就绪：

- **Wayland**：`globalStopReady = false`（`notSupported`）。后端拒绝使能，回环探针会话除外。多数主流发行版的 GNOME / KDE 默认会话是 Wayland，这类桌面开箱即是「不可使能」，除非登录时改选 X11 会话。这是红线（不误报就绪）的直接代价；解除它需要 compositor 提供的合法全局输入途径（如 `libei` / Input Capture portal），不在本决策内。
- **Windows 没有系统级的「熄屏」广播**：熄屏不触发失能。睡眠、锁屏、注销 / 断开会。
- **Linux 的 login1 会话信号不区分是否本会话**：多席位机器上别的会话加锁也会失能（方向是从紧的）。任一条 D-Bus 总线连不上时 `lifecycleMonitor = unavailable`，这时睡眠 / 锁屏不会自动失能，界面必须把这一点显示出来。
- **安全输入**（密码框等打开时）：macOS 读不到停机键，上报 `secureInput`，后端拒绝使能。
- **窗口从启动起就不在屏上**（例如在全屏应用的空间里启动）：WKWebView 对不在屏上的窗口不执行脚本，页面脚本与心跳都不会运行，看门狗触发。方向是失能。正常启动（用户点开应用）不会出现。
- **App Nap**：用的是 `NSActivityUserInitiated`（原生应用用 `.latencyCritical`），没有在真实 App Nap 条件下验证过。

## 对界面的要求（交接清单）

全项目界面只由 Antigravity 修改。以下是后端已经就绪、界面还需要跟上的各项，本 PR 不改 `app/web/`：

1. `app/web/src/status.ts` 自己算了一份 `canEnable`（`!enabled && connected && !estopLatched && !robotEstop && !watchdogTripped`），不含「全局停机就绪」与运行态配置锁。后端现在会拒绝这类使能，按钮却仍显示可点。改为读状态里的 `canEnable`、`enableRefusal`、`canStartPractice`、`practiceRefusal`、`configLocked`。
2. `enableRefused` 现在是原因码（例如 `modeChanged`、`globalStopUnavailable`），按它出提示。
3. 权限页（`pages/PermissionsPage.tsx`）的「当前尚未提供后台全局快捷键…」已过时。macOS 需要「输入监控」权限：提供请求按钮调用 `core_request_listen_access`，展示 `globalStopState`；未就绪时不得显示快捷键提示。
4. 展示 `stopGateExempt`（回环探针会话中）与 `lifecycleMonitor`（不可用时提示「睡眠 / 锁屏不会自动失能」）。
5. `joystickCount` 是真实手柄数，不是 6。
6. 急停复位只走独立控件或 `Esc + I`；锁存态下再点急停不得复位。

## 验证

- **Swift（先红后绿）**：`Tests/DSCoreTests/CoreBridgeSafetyTests.swift` 共 13 个用例 251 项断言，覆盖使能门禁、与 `SafetyGate` 的 64 组状态对照与优先级、6 槽手柄、Practice 门禁与中止、运行态配置锁与维护锁、停机键判定表与有状态流转、急停不复位、生命周期失能、全局停机就绪丢失、真实回环下的看门狗与机器人回传急停、C ABI。修复前 `test-core.sh` 128 项失败，修复后 4631 项全过（并入 PR #140 之后同一套是 4687 项）。
- **Rust（先红后绿）**：`shell_safety` 10 项（结构守卫）、`shell_platform` 11 项（FFI 常量对 Swift 源码、键码映射、Windows 消息分类、C ABI 往返、回环判定、UI 线程戳默认开启、Linux 会话判定表）、`lifecycle_macos` 6 项（真实通知路径，只在 macOS 上链接）。修复前 9 项失败、0 项通过。Linux 会话判定表另有一次独立的先红后绿：旧逻辑在「没写 `XDG_SESSION_TYPE` 的 Wayland 会话 + XWayland」一格返回可以监听。
- **注入脚本**：`node --test` 21 项。
- **冒烟（macOS，真 Tauri 应用 + 真 WKWebView，窗口落内建屏）**：`MDS_SMOKE=core` 39 项、`MDS_SMOKE=robot` 39 项全过；非回环主机被拒（退出码 2）。
- **开发态**（`npx tauri dev` 的等价物：Vite 开发服务器 + 普通 `cargo build`）：页面在 `devCsp` 与注入脚本下照常加载并挂载，页面自身 0 次 CSP 违规。冒烟的「页面在严格 CSP 下加载」与「内联脚本被拦」两项只对生产构建有意义（开发态故意允许内联脚本），所以冒烟与 `scripts/build-app-linux.sh` 都跑在嵌入打包页面的构建上。
- **UI 线程心跳探针**（`MDS_PROBE=ui-liveness`，macOS 27.3）：窗口可见但应用不在前台、被不透明窗口完全盖住、隐藏、最小化、还原，看门狗触发均为 0；阳性对照（泵停止戳）30/30 触发。
- **入口**：`scripts/test-tauri-shell.sh`（`validate-all.sh` 自动发现）依次跑 Swift 动态库构建、`cargo test`、`node --test`、两个冒烟。
- **Linux（实体主机，x86_64，glibc，Rust 1.99，Swift 6.4.2）**：`scripts/test-core.sh` 4626 项断言 0 失败（含 13 个 CoreBridge 用例）；`swift build --product DSCoreFFI` 产出 `libDSCoreFFI.so`（25 个 `ds_core_*` 符号）；`cargo test` 通过（`shell_platform` 11、`shell_safety` 10；`lifecycle_macos` 在这个平台只打印 skipped，照样编译、链接）；`node --test` 21 项；`cargo build --features tauri/custom-protocol` 成功；Xvfb 里 `MDS_SMOKE=core` 24 项全过。那次冒烟的状态行是 `globalStopState = "ready"`、`stopGateExempt = false`、`lifecycleMonitor = "active"`：X11 监听真的在 X 服务器上选上了原始按键事件，四条 D-Bus 订阅都成功，内联脚本被 CSP 拦下而页面照常加载。
- Linux 这条路是边编译边修出来的，每一处都记在提交里：`std::stream::Stream` 在稳定版 Rust 上不存在；x11rb 的扩展请求要经 `ConnectionExt` trait；zbus 的 `body()` 按值返回；`--product DSCoreTests` 不会顺带产出 `.so`；冒烟窗口在隐藏的 GTK 窗口上拿不到显示器。在此之前，这个 crate 在 Linux 上根本编译不过。

### 未验证

- **macOS「输入监控」已授权」路径**：开发终端没有该权限，`globalStopState` 一直是 `permissionRequired`。事件tap 收到真实后台按键、就绪状态上报、就绪后的使能放行都没有在真机上跑过。
- **真实后台按键**：所有平台都没有在「应用未聚焦时按空格」的真实条件下验证；冒烟里的全局空格是直接经 C ABI 报给桥接层的。
- **Windows**：代码只在本地做过 MSVC 目标的类型检查（`cargo check --tests --target x86_64-pc-windows-msvc`，资源编译用桩）。低级键盘钩子、窗口子类化、会话通知都没有在 Windows 上运行过。
- **Linux**：X11 监听只证明了「能连上并选上事件」（而且是在 Xvfb 里），没有在真实桌面上按过后台按键；D-Bus 监视只证明了订阅成功，没有收到过真实的锁屏 / 睡眠信号。Wayland 路径只有判定表测试。
- **真机**：没有连接真实机器人。看门狗触发后的失能、急停锁存都只在本机模拟器上验证。
- **真实 App Nap**、**真实睡眠 / 锁屏 / 切换用户**：macOS 生命周期观察者用进程内通知与私有名字的分布式通知验证了路径，没有做真实的锁屏或睡眠。

真机验证条目并入 `docs/bench-checklist.md`。
