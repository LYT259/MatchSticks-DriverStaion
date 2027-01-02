# MatchSticks Driver Station — 开发者文档

> 本文面向贡献者：构建、仓库结构、分支模型、三平台全量验证、发版规则与兼容边界。面向 FIRST 用户的介绍见各语言 README（`README.md`、`README.zh-CN.md` 等 8 份，语言集合与 PathBlender 一致）；应用界面语言为简体中文 / English。权威计划书《可行性研究报告》为内部文档，不入公开库。

> 📦 当前状态：**Phase 1–4（无硬件部分）完成**（2026-10-01：Apple 全量 UI 重做、Sparkle 应用内自动更新、内置 WebUI、摄像头 MOCK 通道、0x2E 手柄输出协议侧、打包版 E2E、分发配套；发布线当前 v0.2.0-alpha.1，2026-12-06）。剩余为真机联调项——照单执行见 [docs/bench-checklist.md](bench-checklist.md)。

## 从源码构建

要求：macOS 14+、**完整 Xcode**（SwiftUI 宏需要；Command Line Tools 缺 `SwiftUIMacros` 插件）。

`scripts/validate-all.sh` 在 Mac **自动发现并逐个执行全部 `scripts/test-*.sh`**（新增脚本自动纳入，不维护手工清单）；下列命令只是本地子集，不能替代三平台全量验证。

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # 完整 Xcode（本机已无 Xcode-beta；装了多版本时按实际路径调整）
swift build
scripts/test-core.sh    # 完整 DSCoreTests（协议金样本/容错 + 安全门禁/时序机/录制回放/迁移/双语/WebUI/SocketCompat/联机房间；0 failures）
MATCHSTICKS_DRIVER_STAION_TEST_ONLY=controlPacketGoldenMin bash scripts/test-core.sh  # 仅供定位，不能替代验收。经端口锁运行，不要直接执行 DSCoreTests --filter。
bash scripts/validate-beta.sh --offscreen  # 日常本地离屏检查，不要求已推送，不登记 beta 或触发 Actions
bash scripts/test-ui.sh --offscreen-only  # 仅原生离屏专项，检查窗口、位图和激活次数
bash scripts/test-ui.sh --windowed-only   # 仅真实窗口交互，保留焦点与 Mini 切换
bash scripts/test-tauri-shell.sh --offscreen-only  # Rust、注入脚本与前端渲染，不含 WKWebView 冒烟
scripts/test-ui.sh      # UI 状态干测试（状态文案/安全门禁/急停锁存与复位快照/连接草稿/设置隔离与地址警告/状态日志/更新流状态机与安全门联动语义；不起 socket 与 HID；含遥测双语专项；0 failures）
scripts/test-ui.sh --real-resources --language english # 同一源码的真实英文资源 + 英文全量；改语言相关测试或产品文案后必跑
scripts/test-ui.sh --real-resources --language chinese # 同一资源包的中文全量对照
                        #   设置域、数据目录、家目录都自动隔离，不读写正式数据目录；要自己指定数据目录就设 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT（退出时不删）
                        #   测试设置 suite 每建一个就登记（#387）：宿主崩溃、被杀、带过滤参数提前退出时由脚本按登记簿删，收尾时延迟复核；只动登记簿里的名字
scripts/test-ui-data-isolation.sh  # 上面这条隔离的回归（桩宿主，不编译）：没设/显式/连续/并行/建不出目录/异常退出；测试设置 suite 的登记簿
swift run MatchSticksDriverStaion   # 运行驾驶台
scripts/test-update.sh  # Sparkle 本地升级链路 E2E + 安全门双阻断 + stable/beta 渠道与离线重试（会启动 App，由主代理串行运行）
scripts/test-e2e.sh     # 打包版 E2E（会启动 App 与模拟器，由主代理串行运行）
scripts/validate-beta.sh # beta 合入后登记并分级检查
scripts/validate-beta.sh --flush # 本批收工立即全量
scripts/validate-beta.sh --status # 检查计时与待验状态
scripts/validate-beta.sh --resume # 恢复中断的本地计时
scripts/validate-all.sh # 三平台全量验证统一入口：Mac 全量 + Linux/Windows 完整 DSCoreTests（见「分支模型」）
```
## 打包发布

```bash
scripts/build-app.sh 0.1.0-alpha.1   # 产出 dist/MatchSticks-DriverStaion-0.1.0-alpha.1.dmg（universal .app + ad-hoc 签名）+ SHA256SUMS
scripts/build-app.sh 0.1.0-alpha.1 --app-only   # 只产 .app（照常 SwiftPM 增量构建、组装、sign-app.sh 重签与 codesign 深校验），跳过 DMG
```

固定端口测试锁（`scripts/port-lock.sh`）在同一默认锁目录上用递增票号排队：`MATCHSTICKS_DS_TEST_PORT_WAIT`（秒，默认 0）为排队与超时上限，超时退出码 3。五个固定端口测试脚本把不碰共享端口的构建放在拿锁前，临近启动复查端口，清理完本任务进程后放锁。锁与构建计时记录以 `MDS_METRICS <json>` 单行打到 stderr；设 `MATCHSTICKS_DS_METRICS_FILE=<路径>` 可额外写纯 JSONL，stdout 与退出码不变。详见 [ADR-0034](decisions/0034-validation-port-queue-and-build-cache.md)。
## 仓库结构

```
Sources/DSCore/                        协议核心：NI 编解码、20ms 控制环、看门狗、连接管理、联机练习房间（协议核心、局域网传输层与房间发现；平台无关）
Sources/MatchSticksDriverStaion/      SwiftUI 应用：DSModel 状态源、十一页 UI + 迷你驾驶台、DSStyle 设计系统、HID、快捷键
Sources/MatchSticksDriverStaionSim/   roboRIO 模拟器（本机端到端验证）
Tests/DSCoreTests/                     协议回归测试（自带 runner）+ 回环集成测试
Tests/MatchSticksDriverStaionUITests/ UI 状态干测试（无 socket/HID/定时器；scripts/test-ui.sh 运行）
scripts/                               图标生成 + 打包/签名工具 + 安装脚本 + 自动发现的 test-*.sh（核心 / UI / 图标 / 文档 / 升级与打包 E2E）+ 三平台全量验证统一入口（validate-all.sh）
.github/workflows/                     仅 Windows 全量验证（GitHub Actions 在本项目的唯一用途）
packaging/                             Homebrew cask 模板 `matchsticks-driver-staion`（自维护 tap `LYT259/homebrew-matchsticks-driver-staion` 用）
mirror/                                Cloudflare Pages 镜像 `matchsticks-driver-staion-mirror`（下载页 + appcast 镜像；部署待定）
docs/                                  协议档案 / 发版操作单（release-kit）/ 真机台架手册（bench-checklist）/ 架构决策记录（decisions/）
```

联机练习房间已接入 SwiftUI 与 Tauri 界面（共 11 页之一），后端由 `DSCore` 协议与房主权威核心（[ADR-0017](decisions/0017-multiplayer-room-protocol-and-host-authority.md)）、局域网传输层与房间发现（[ADR-0020](decisions/0020-multiplayer-room-transport-and-discovery.md)）及控制宿主桥接（[ADR-0024](decisions/0024-multiplayer-room-tauri-host-bridge.md)）驱动；跨机混合组房与双机真机台架验证仍待完成（见 [台架手册](bench-checklist.md)）。房间协议不直接发送使能，本机安全门与急停保持最高优先级。

## 分支模型

`feat/*`、`fix/*`、`docs/*` → PR → **beta**（集成分支）→ 累计用户可感知改动达标后提醒用户 → **用户明确同意** → 重新跑三平台全量验证 → **stable**（稳定分支名 = `stable`；**主干与发布基线**，仓库默认分支；Latest Release 从 stable 打 tag）。GitHub Releases 的标题 = 产品名 + 版本号（= tag）：beta Pre-release 按累计用户收益择机发布（不标记为 Latest），`stable` 发布后才标记为 Latest Release——规则见 [发版工具包](release-kit.md) 第六节。

### 三平台全量验证（发版门禁）

- **平台**：macOS（本机）、Linux（优先配置的实体 SSH 主机）、Windows（GitHub Actions）；
- **Linux 不可达时**：立即停止并询问「是否允许使用 GitHub 提供的 Linux 环境进行验证」，未获明确批准不得自动切云端。只有用户回答「允许」后，才可运行 GitHub `ubuntu-24.04` 的完整 `DSCoreTests`；结果必须标注为云端 fallback，不能冒充实体验证。批准方式：PR head 提交信息包含「允许使用 GitHub Linux 验证」，或在 `workflow_dispatch` 输入 `linux_approval=允许`；
- **时机**。合入 `beta` 后运行 `bash scripts/validate-beta.sh`。纯文档沿用 [ADR-0019](decisions/0019-docs-only-validation-exemption.md) 的 `scripts/test-docs.sh` 豁免。仅核心测试变更跑三端核心专项，离线工具和纯样式跑对应专项。普通改动满 5 次、满 4 小时或收工时全量。安全、协议、网络、FFI、构建、未知及混合变更立即全量。白名单、计时进程、失败恢复和工作树保留要求见 [ADR-0033](decisions/0033-validation-coordination.md)。
- **验收边界**。无基线时先全量。专项完成不代表全量通过。发 beta 需要同一 SHA 全量通过。用户批准后，合并 stable 前用 `bash scripts/validate-all.sh --stable` 重新验收。独立复验用 `--fresh`。
- **通过标准**：三端实际运行并全部通过才算通过；失败 / 未运行 / 跳过一律不算通过，任一端未通过不得继续（不得合 stable、不得发版）；
- **执行范围**：Mac 自动发现并逐个执行全部 `scripts/test-*.sh`，覆盖完整 `DSCoreTests` 与 macOS App / UI / E2E；Linux / Windows 各自运行完整 `DSCoreTests`（`scripts/test-core.sh` / `.github/workflows/full-validation.yml`，不做抽样或过滤），不构建、不运行 Windows / Linux App。三端全过 ≠ Windows / Linux 上有可用 App；
- **同一 SHA 预检**：任何平台测试开始前，要求工作树干净、当前分支已推送、本地 `HEAD` 与 `origin/<branch>` 一致；Mac 只在该树运行，Linux 只同步该树，Windows 只接受相同 `headSha` 的 run。不一致即失败，不复用其他 SHA 的结果；
- **运行前提**：`MATCHSTICKS_DS_LINUX_SSH_HOST` 指向已配置的实体 Linux 主机、`gh` 已登录；脚本只做验证——不合并 beta/stable、不发 Release、不替换 `/Applications`；
- **beta → stable 的触发**：按自上个 stable 以来累计的用户可感知改动评估——一个值得写进 Release notes 的新功能 / 显著改进，或一批明显修复；纯内部 CI / docs / 重构不算。完成 beta 交付时只提醒「可能可以合并」，合并与发版等用户明确同意；
- **统一入口**：`scripts/validate-all.sh`（与三平台核心任务一同交付）；**脚本存在或能跑 ≠ 验证通过**，证据以实际运行输出（记入工程日志）为准；
- **beta → stable 之后**：重新检查 GitHub 仓库 About（简介、homepage、topics）、8 份 README 与 Release 正文模板是否仍与现状一致——平台支持范围、语言、更新通道、下载对照表任一变化都要同步。

决策记录见 [ADR-0003](decisions/0003-three-platform-validation.md) 与 [ADR-0019](decisions/0019-docs-only-validation-exemption.md)（纯文档免验修订）；更新通道与连通性决策见 [ADR-0004](decisions/0004-update-channels-and-connectivity.md)；协议核心可移植性 ADR：[ADR-0005](decisions/0005-portable-dscore-validation.md)。

### Shell 脚本的退出状态（#386）

macOS 自带的 `/bin/bash` 是 3.2，它同时开着 `set -e`、又设了 `trap … EXIT` 的脚本碰到未定义变量这类展开错误时不会非零退出：主壳里出错是带着 0 跑进 EXIT trap、脚本以 0 结束，调用方记成通过；管道或后台子壳里出错是子壳把 EXIT trap 跑一遍再以 0 退出，脚本接着往下跑。bash 4 起没有这个毛病。所以 `scripts/` 下的脚本守下面几条（`scripts/test-validation-scripts.sh` 查写法，`scripts/test-exit-guard.sh` 查行为，两者都在 `validate-all.sh` 的自动发现里）：

- 要设 EXIT trap 的脚本不直接写 `trap`，而是 `source scripts/exit-guard.sh`，用 `matchsticks_exit_guard_install '<清理命令>'` 装 trap，脚本最后一句写 `matchsticks_exit_guard_finish`：没走到末尾却要以 0 退出的，一律按失败处理；开着 `set -e` 时，管道或后台子壳里被吞掉的展开错误也会在收尾时判失败；清理只在主壳里跑一次。没开 `set -e` 的脚本（`validate-all.sh`、`build-*-linux.sh`）里状态没被检查的管道出错，保护机制看不到，这类脚本要自己查管道的状态。
- 有意的提前成功退出（比如跳过某一步）写 `matchsticks_exit_guard_exit 0`，不写 `exit 0`；非零的 `exit` 和 `install` 之前的早退（如 `--help`）不用改。脚本自己的信号 trap 照旧写在 `install` 之后。
- `$变量` 后面紧跟中文标点等非 ASCII 字符时写 `${变量}`：bash 3.2 会把它并进变量名，报成未定义。
- 展开错误出在 `"$(...)"` 或 `<(...)` 里、又只是某条命令的参数时（`echo "值：$(…)"`），各版本的 bash 都让外层命令照常成功，`exit-guard.sh` 看不到；`validate-all.sh` 因此把每个脚本的 stderr 另存一份，以 0 退出却留下 bash 自己报的错的同样判失败。别的调用方要自己查，或者先把结果赋给变量再判断。

## 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| Phase 1 | NI 协议栈 + Apple 风格核心 UI（roboRIO 1/2 可用 MVP） | ✅ 完成 |
| Phase 2 | NI 全功能：Practice ✅、dslog + WPILog ✅、Charts ✅、Dashboard 启动 ✅、DS 自身监控 ✅（XInput 震动待硬件：GCDeviceHaptics 引擎链路 + 实物手柄） | ✅ 基本完成 |
| Phase 3 | MRCCOMM V2 协议栈 ✅（金样本验证）+ NT4 server（6767，异构联测通过）+ OpMode 选择 ✅（Alerts/Display 待真机核对） | ✅ 协议层完成 |
| Phase 4 | 迷你视图 ✅、权限引导页 ✅、应用内更新（Sparkle，含安全门与本地升级链路 E2E）✅、内置 WebUI ✅、摄像头 MOCK 通道 + DS 槽位 ✅（真实协议待真机）、0x2E 手柄输出协议侧 ✅（物理震动待真机）、打包版 E2E ✅、分发配套 ✅、全局后台停机键与输入监控门禁 ✅（系统权限与台架验收按实测记录）；余真机联调项（[台架手册](bench-checklist.md)） | ✅ 无硬件部分完成 |
## 改名与兼容（2026-11-22 / 2026-11-23 / 2026-11-24）

本仓库自 2026-11-22 起由 **GH Driver Station** 更名为 **MatchSticks DS**，2026-11-23 二级更名为 **MatchSticks Driver Station**，2026-11-24 按用户指定把无空格名称修正为 **`MatchSticks-DriverStaion`**（"Staion" 少一个 o，属用户指定拼写，原样使用；仓库 `LYT259/MatchSticks-DriverStaion`）。带空格显示名仍为 **MatchSticks Driver Station**；2026-11-23 的中间形态 `MatchSticks-Driver-Station` / `MatchSticksDriverStation` / `MATCHSTICKS_DRIVER_STATION_*` 降级为兼容别名。兼容约定：

- 应用 bundle ID 保持 `org.ghfrc.driverstation`，设置域与 Sparkle 更新链延续；旧版可直接用新版应用替换，旧数据按下方规则迁移；
- 设置键前缀保持 `matchsticks.` 不变（新键缺失时回退读取旧 `ghds.*`；二级更名与拼写修正均有意不引入新设置前缀）；环境变量使用 `MATCHSTICKS_DRIVER_STAION_*`，缺失时依次回退 `MATCHSTICKS_DRIVER_STATION_*`、`MATCHSTICKS_DS_*`、`GHDS_*`；
- 数据目录改为 `~/Library/Application Support/MatchSticksDriverStaion`，启动时从 `MatchSticksDriverStation`、`MatchSticksDS` 与 `GHDriverStation` 链式保留式迁移——旧目录与旧数据不删除、不覆盖；新目录无法创建或不可写时，`SupportDirectory` 按 `MatchSticksDriverStation → MatchSticksDS → GHDriverStation` 选择第一个已存在且可写的旧目录，均不存在则按需创建 `GHDriverStation`，回退时不向旧目录迁移；
- `.dsrec` 魔数保持 `GHDSREC1`，旧录制文件可直接回放；Sparkle Ed25519 密钥路径不变。

完整映射与兼容理由见 [ADR-0001](decisions/0001-matchsticks-ds-rename.md) 与 [ADR-0006](decisions/0006-matchsticks-driver-staion-rename.md)。
## 发版规则摘要

完整操作单见 [发版工具包](release-kit.md)，决策见 [ADR-0003](decisions/0003-three-platform-validation.md) 与 [ADR-0009](decisions/0009-release-format-and-doc-languages.md)。

应用内更新分 **stable** / **beta** 两条通道，读的是**同一个 appcast**（`releases/latest/download/appcast.xml`，即当前 Latest Release 的 `appcast.xml` 附件）：不带 `<sparkle:channel>` 的 stable 默认条目所有客户端可见，带 `<sparkle:channel>beta</sparkle:channel>` 的条目仅 beta 通道客户端可见；两条通道都经同一安全门安装。功能合入 `beta` 且三端全量通过后，由负责交付的智能体决定是否创建对应 beta Pre-release。合并和全量通过均不自动触发发布。普通改动按批发布，优先等一项可独立试用的功能完成，或多项修复值得用户一起升级。影响安全、数据完整性或阻塞使用的修复可提前发布。纯文档、测试、内部 CI 和重构不单独发版。发布前核对上次 beta 以来的累计改动、目标 SHA 的三端全量结果和已有版本，避免多会话重复发布。暂缓时记录原因和下次评估条件，不创建 tag、Release 或更新 appcast。决定发布时，在**同一次 beta 发布操作**里把 beta 条目并入当前 Latest 的 appcast（stable 默认条目原样不动），未全绿不得发布；stable Latest 仍需用户批准 stable 链（合并与发版均须明确授权）。

> **生产自动更新可用性前提（2026-11-24 回读，部分满足）**：仓库现为 Public，匿名 Latest appcast 返回 200；Cloudflare 镜像尚未部署。镜像部署并回读、真实客户端升级实测通过之前，**不得宣称现网应用内更新可用**，本地升级 E2E 也不构成生产可用证据。

> **Release 标题与 Pre-release 规则（2026-11-24 起，2026-11-29 修订）**：GitHub Release 标题 = **产品名 + 版本号（= tag）**（2026-11-29 起；此前为「标题只写版本号（= tag）」，示例 `v0.1.0-alpha.8`），如 `MatchSticks Driver Station v0.1.0-alpha.8` / `MatchSticks Driver Station v0.1.0-beta.20261129.1`；不得在标题写改动内容、功能名、Phase、摘要或破折号；改动内容只放 Release 正文——英文在前，其余 7 种文档语言各一个 `<details>` 折叠块（共 8 语，见 [ADR-0009](decisions/0009-release-format-and-doc-languages.md)）；正文在 Assets 之上带平台下载对照表。GitHub 仓库首页与 Releases 页顶部只突出 Latest，完整列表才会展示所有带 Pre-release 标记的版本。同一版 beta 可覆盖多个合并提交，不标记为 Latest。历史 Release 本轮不改写（2026-11-24 口径，指当时那一轮）；其标题已于 2026-11-29 按用户点名统一为上述格式；批量改历史须另行点名。

GitHub 仓库首页与 Releases 页顶部只突出 Latest，完整列表才会展示所有带 Pre-release 标记的版本。更新通道与连通性决策：[ADR-0004](decisions/0004-update-channels-and-connectivity.md)；协议核心可移植性 ADR：[ADR-0005](decisions/0005-portable-dscore-validation.md)。

## beta → stable 之后

合并 `stable` 并发布新的 Latest Release 之后，重新检查 GitHub 仓库 About（简介、homepage、topics）、8 份 README 与 Release 正文模板是否仍与现状一致——平台支持范围、语言、更新通道、下载对照表任一变化都要同步。

## Tauri 移植（ADR-0010）：构建与验证

- **结构**：`Sources/DSCoreFFI`（Swift → C ABI，`swift build --product DSCoreFFI`）、`app/`（npm 根）、`app/web`（React 19 + TS）、`app/src-tauri`（Rust 壳，链接 `libDSCoreFFI`，`DSCORE_FFI_DIR` 指向 SwiftPM 产物目录）。现有 SwiftUI 应用与测试不变。
- **Mac**：`swift build --product DSCoreFFI` → `cd app && npm install && npx tauri dev`；冒烟 `MDS_SMOKE=robot`（连本机模拟器）/ `MDS_SMOKE=core`（无机器人）。
- **Linux（实体主机）**：`scripts/setup-linux-host.remote.sh`（一次性：rustup/cargo 镜像、Node LTS、libudev 用户级 shim；均用户级，不需要 sudo）→ `scripts/build-ffi-linux.sh`（`libDSCoreFFI.so`，拷回 `.build/ffi/linux-<arch>/`）→ `scripts/build-app-linux.sh`（xvfb 下 `MDS_SMOKE=core`）。主机的 `swift_static` 已删除，`.so` 动态依赖 17 个 Swift 运行库，打包时须随应用带上。
- **Windows（GitHub Actions，`tauri-windows.yml`）**：Swift 6.4.2 → `DSCoreFFI.dll`（`-static-stdlib`）→ 从 VS Redist 复制 7 个 VC++ 运行库 DLL → Node / Rust → `tauri build --bundles nsis`。`tauri.windows.conf.json` 把 DLL 与运行库作为资源放进 exe 同目录（Tauri 在 Windows 上就是这样落盘）。
- **Windows 实测结论（2026-11-30，Parallels + Windows 11 Pro 26H2 ARM64）**：① 全新 Windows 没有 `MSVCP140.dll`，Swift 运行库依赖它且无法静态链入（Swift 6.4 没有 `-static-msvcrt`）→ 安装包必须 app-local 自带 VC++ 运行库 DLL；② x64 产物在 ARM64 Windows 上经系统 x64 模拟正常运行；③ 官方 FRC Driver Station 开机自启并占用 UDP 1120/1121/1135/1145/1150，与本软件冲突（1150 绑定失败 → 无法连接），运行前必须关闭官方 DS，界面须明确提示；④ 资源包 `MatchSticksDriverStaion_DSCore.bundle` 未随 Windows 产物分发时英文表退化为空（不崩溃），正式打包必须带上；⑤ Windows → Mac 模拟器端到端（连接 / 使能 / 急停锁存与复位 / 统计）通过，`MDS_SMOKE_HOST` 指向模拟器主机。
- **安全对等（[ADR-0021](decisions/0021-tauri-shell-safety-parity.md)）**：安全判断只在 `Sources/DSCoreFFI/CoreBridge.swift` 做，界面与壳层都只是调用方；心跳只能来自 UI 线程（泵线程每 20 ms 让 webview 在 UI 线程上执行一次心跳，界面卡住 0.2 秒即失能）；全局停机键只观察、不注册热键（红线：不用 `tauri-plugin-global-shortcut` / `RegisterHotKey`）；运行态配置锁、维护锁、生命周期失能、6 槽手柄都在后端强制；`csp` 严格，冒烟只许回环。回归入口 `scripts/test-tauri-shell.sh`（`validate-all.sh` 自动发现：`cargo test` + `node --test` + 冒烟 core/robot，可用 `--no-smoke` 跳过冒烟）。窗口状态下的心跳探针：`MDS_PROBE=ui-liveness`。界面侧待办见 ADR 的「对界面的要求」。
- **待验证**：Windows 实体手柄映射（需 USB 直通或 ViGEm 虚拟手柄）、`.local` mDNS 解析（需同网段的 mDNS 发布者或真机 roboRIO）、NSIS 安装包的实际安装体验（用户双击）。
