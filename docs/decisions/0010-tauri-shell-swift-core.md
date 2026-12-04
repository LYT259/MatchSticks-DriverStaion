# ADR-0010：三平台统一技术栈——Tauri 壳 + Swift 协议核心（C ABI）

- 状态：已采纳（2026-11-29，第 0 阶段进行中）
- 关联：[ADR-0003](0003-three-platform-validation.md)（三平台验证矩阵）、[ADR-0005](0005-portable-dscore-validation.md)（DSCore 可移植性）
- 取代：无。现有 SwiftUI 应用在功能对等前继续发布；本文记录的是新增的跨平台实现路线。

## 背景

- 项目自 2026-11-23 起在 macOS / Linux / Windows 三平台验证 `DSCore`，但应用本体仍是 macOS 专用（SwiftUI + AppKit）。用户 2026-11-29 明确：三端验证的初衷是三平台都要有可安装的软件。
- 代码测量（beta@a2c2ee8）：`DSCore` 7,224 行已三平台通过；应用层 13,947 行 / 58 文件全部依赖 Apple 专有框架（SwiftUI 32、AppKit 13、Network.framework 5、IOKit 5、Charts 2、Sparkle 1），UI 干测试 9,217 行仅 macOS。界面层无法在 Windows / Linux 复用。
- 评估文档：`engineering-log/evaluations/2026-11-29-windows-linux-port-evaluation.md`（内部）。

## 决策

1. **技术栈**：三平台统一为 **Tauri 2 + React 19 + TypeScript**（与 PathBlender 同栈）。`DSCore` 保持 Swift 不变，新增 `DSCoreFFI` 目标以 `@_cdecl` 导出 C ABI（dynamic library），Rust 侧链接调用；Windows / Linux 以 `-static-stdlib` 静态链接 Swift 运行时。
2. **接口边界**：UI 写控制意图（使能 / 急停锁存 / 模式 / 联盟）与手柄快照（JSON）；`DSClient` 每控制周期经 `snapshotProvider` 读取；状态由桥接层累积成 JSON，Rust 以 50 Hz 轮询；使能门禁复用 `SafetyGate`，急停复位沿用「先清锁存再发 restartCode 脉冲」语义；UI 存活经 `heartbeat()` 打点驱动看门狗。
3. **手柄**：采集层整体替换为 Rust `gilrs`（Windows XInput/DirectInput、Linux evdev、macOS），映射到核心既有的 `JoystickData` / `JoystickDescriptor`；设备映射以 DSCore 的金样本为准。
4. **更新**：Tauri updater（stable / beta 双通道逻辑移植），保留「失能 + 未连接 + 无锁存才允许重启」的安全门；现有 macOS Sparkle 客户端经既有 appcast 升到 Tauri 版后由 Tauri updater 接管。
5. **GitHub Actions 例外**：项目红线 5 对 Tauri 应用的 Windows 构建 / 打包开例外；Linux 构建在实体主机，macOS 构建在本机。
6. **验证**：第 0 阶段先用 C 调用方与 Python ctypes 冒烟 ABI，再对本地 roboRIO 模拟器做端到端（连接 / 使能 / 急停 / 复位 / 统计）；Windows 手柄映射与 `.local` 解析待虚拟机环境（用户后续决定）；实体硬件验收只能在有硬件时做。

## 影响

- `Package.swift` 新增 `DSCoreFFI` library 产品与目标；`Sources/DSCoreFFI/{CoreBridge,CABI}.swift` + `include/dscore_ffi.h`。
- 新增 `app/`（Tauri 壳 + Web 前端）随第 0 阶段后续提交；现有 SwiftUI 应用与测试不动。
- 工作量量级 9–14 周到三平台功能对等（阶段拆分见评估文档）；每阶段走分支 → PR → beta → 三端全量验证。

<<<<<<< HEAD

## 第 0 阶段验证记录（2026-11-29/30）

- Mac：ctypes ABI 16/16；模拟器端到端 7/7；Tauri 壳 `MDS_SMOKE=robot` 13/13、`=core` 11/11；DSCoreTests 1230/0。
- Linux 实体主机：`libDSCoreFFI.so` + C 冒烟；Tauri 壳 xvfb 下 `MDS_SMOKE=core` 11/11。
- Windows CI：首个 x64 NSIS 安装包（run 46269190353）；修正 VC++ 运行库 app-local 分发后 run 46409259969 产出含 8 个 DLL 的安装包。
- Windows 虚拟机（ARM64）：自给自足构建 `MDS_SMOKE=core` 11/11；关闭官方 FRC Driver Station 后 `MDS_SMOKE=robot` 连 Mac 模拟器通过（连接 / 使能 / 急停 / 复位 / 统计）。
- 修复的真问题：`Bundle.module` 在 dlopen 宿主里 fatalError（`DSCoreResources` 定位器）；Windows 缺 MSVCP140（app-local 运行库）；Linux tmpfs 被构建产物撑爆（cargo target 放磁盘）；libudev-dev 缺失（用户级 shim）。
- 未验证：Windows 实体手柄映射、`.local` mDNS、NSIS 安装体验。构建与操作细节见 `docs/development.md`「Tauri 移植」。

## 第 1 阶段：主界面移植与像素对照验收（2026-12-04）

主窗口的九个页面（驾驶、连接、手柄、Mac、机器人、摄像头、控制台、权限、设置）已全部移植到 React + TS。
Mac 版以 SwiftUI 原版为基准做像素对照，不采用「风格近似」的写法：

- 基准：`Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift` 把真实 `RootView` 离屏渲染成
  1100×720@2x 的 PNG（9 页 × 5 状态 × 浅/深色，共 90 张）。离屏渲染改为「显式 2x 位图 + 2x 缩放图形上下文」，
  内建 Retina 屏不在线（合盖或外接 1x 显示器）也能出同样的基准图。
- 对照：`scripts/web-snapshot.swift` 用同一套 WKWebView 给 Tauri 前端截同样的帧（`scripts/ui-page-check.sh` 单页调用，
  `MDS_VITE_PORT` 指定端口可并行）；`scripts/ui-probe.swift` 提供行/列范围、取色、区域差值统计；
  `scripts/ui-diff.swift` 逐像素比较并标红。
- 验收口径：同一帧内元素位置差 ≤ 0.5pt，整图 >24 通道差的像素 ≤ 0.5%（阈值吸收显示器色彩配置转换和文字抗锯齿噪声）。
  目前九页各帧差异约 0.7–2%，剩余主要是中文标点宽度差（系统界面字体 vs 浏览器回退字体）与个别文字的亚像素偏移。
- 逐像素对齐的关键事实，已写进 `docs/tauri-ui-parity.md` 与各页面样式：不加 `-webkit-font-smoothing`（默认即与 SwiftUI 一致）、
  SF Symbols 按原字号字重导出成位图再用 CSS mask 着色（`scripts/export-sf-symbols.swift`）、
  描边一律用内阴影而不是会占位的 `border`、各字号行高与基线微调、按钮和输入框的原生外观全部关闭。
- 练习赛的核心逻辑（时序、比例时间线、可拖分隔线、赛季预设、开始/A-Stop）已移植到 TS 并经 FFI 接入（`core_practice_start/stop/presets`）。
- 参考模式下文字固定为简体中文、运行时间固定为 0、计数器为 0，与 SwiftUI 夹具一致。

未接通（留待后续阶段，不臆造数据）：模拟器启动、Mac 的 GPU/内存/温度/电池/网络摘要、手柄详情与按键反馈、
CAN 错误计数与故障计数、设备版本、Mini 窗口、更新器（Tauri updater 尚未接入）、设置项在核心的持久化、
打开系统设置与权限重检、练习赛音效与倒计时语音、手柄拖排。真实窗口的最终验收用 `web-snapshot` 全套帧，
Tauri 窗口的 `screencapture` 仅在有 Retina 屏时补充。
