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

## 第 0 阶段验证记录（2026-11-29/30）

- Mac：ctypes ABI 16/16；模拟器端到端 7/7；Tauri 壳 `MDS_SMOKE=robot` 13/13、`=core` 11/11；DSCoreTests 1230/0。
- Linux 实体主机：`libDSCoreFFI.so` + C 冒烟；Tauri 壳 xvfb 下 `MDS_SMOKE=core` 11/11。
- Windows CI：首个 x64 NSIS 安装包（run 46269190353）；修正 VC++ 运行库 app-local 分发后 run 46409259969 产出含 8 个 DLL 的安装包。
- Windows 虚拟机（ARM64）：自给自足构建 `MDS_SMOKE=core` 11/11；关闭官方 FRC Driver Station 后 `MDS_SMOKE=robot` 连 Mac 模拟器通过（连接 / 使能 / 急停 / 复位 / 统计）。
- 修复的真问题：`Bundle.module` 在 dlopen 宿主里 fatalError（`DSCoreResources` 定位器）；Windows 缺 MSVCP140（app-local 运行库）；Linux tmpfs 被构建产物撑爆（cargo target 放磁盘）；libudev-dev 缺失（用户级 shim）。
- 未验证：Windows 实体手柄映射、`.local` mDNS、NSIS 安装体验。构建与操作细节见 `docs/development.md`「Tauri 移植」。
