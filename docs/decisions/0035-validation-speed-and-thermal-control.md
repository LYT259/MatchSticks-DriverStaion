# ADR-0035：三平台验证提速、缓存复用与本机温控

- 状态：已采纳
- 日期：2026-12-31
- 关联：局部修订与补充 [ADR-0033](0033-validation-coordination.md) 与 [ADR-0034](0034-validation-port-queue-and-build-cache.md)；保留三端同一 SHA、全量覆盖与发版安全门禁不变

## 背景

ADR-0033 与 ADR-0034 落地后，常规三端全量验证仍需 34–46 分钟，多会话叠跑时可达 60–90 分钟，且本机笔记本长期处于高 CPU 与高温状态。实测定位到五类瓶颈：

1. 多会话去重键包含 `MATCHSTICKS_DS_TEST_PORT_WAIT` 与 `PATH`，同提交不同等待参数无法订阅共享；`beta` 前进后旧提交验证继续跑完 40 分钟，必在收尾报错作废。
2. `Package.swift` 无条件声明仅 macOS 使用的 Sparkle 依赖，实体 Linux 每次因无本地缓存直连 GitHub 拉取 45,547 个对象，耗时可达 6 分钟并偶发断连；远端临时目录每次全冷编 Swift 再花 2–3 分钟。
3. 新开验收工作树不复用 Rust `target`（每次冷编 Tauri 耗时 ~12 分钟），且本机 `test-update.sh` / `test-background-performance.sh` 默认编双架构 universal Release 包，加重 CPU 与发热。
4. 编译器（`swift build` / `cargo`）在 macOS 上默认占满全部逻辑核且无调度降权，导致前台卡顿与机身高温。
5. `DSCoreTests` 单线程串行且全程持有固定端口锁（Mac ~14m / Linux ~22m / Windows ~27m），而 80% 以上套件并不占用固定端口 `1110/1150/1740`。

## 决策

### 1. 去重键收敛与旧 `beta` 验证平滑让位

- `scripts/validation_state.py` 的去重哈希排除不影响验证契约的运行调优变量：`PATH`、`MATCHSTICKS_DS_TEST_PORT_WAIT`、`MATCHSTICKS_DS_WINDOWS_POLL_SECONDS`、`MATCHSTICKS_DS_BUILD_JOBS`、`MATCHSTICKS_DS_BUILD_NICE`、`MATCHSTICKS_DS_TEST_JOBS`、`MATCHSTICKS_DS_FRESH_BUILD`、`MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE`、`CARGO_TARGET_DIR`、`CARGO_BUILD_JOBS`。不同契约变量（如观测窗长度、`MDS_SMOKE_*`、`DEVELOPER_DIR`）仍参与哈希。
- `scripts/validate-beta.sh` 在登记到更新的 `beta` 提交时，经 `validation_batch.py attach` 核对 `beta.json` 中先前活跃的常规 `beta` 执行者（验证 PID 与 `ps -o lstart=` 身份，且旧提交是新提交的祖先）。确认过时后只向旧 `validate-beta.sh` 发 `TERM` 触发其原有退出保护与锁释放，不强杀、不触碰同提交执行者、不触碰 `--fresh` / `--stable` 或开发分支进程。

### 2. 条件化 Sparkle 依赖与受控增量构建缓存

- `Package.swift` 用 `#if os(macOS)` 仅在 macOS 声明 Sparkle 依赖与 `MatchSticksDriverStaion` 应用目标。Linux 与 Windows 的 `DSCore` / `DSCoreTests` / `DSCoreFFI` / `MatchSticksDriverStaionCLI` 构建零 Sparkle 依赖。macOS 依赖图与 `Package.resolved` 不变；非 macOS 在真实 git 工作树运行 `test-core.sh` 时，若 `Package.resolved` 原先干净且被 SwiftPM 清理，收尾自动恢复以保工作树干净。
- 实体 Linux 仍坚持 `git archive <HEAD_SHA>` 解包到每次 `mktemp -d` 的独立干净目录；常规 `full` / `core` 允许 `scripts/test-core.sh` 在非阻塞锁保护下用 `rsync -a --delete --checksum` 同步到按 Swift 版本隔离的增量构建目录编译，再将可执行文件、动态库与 `.resources` 拷回本次目录执行。缓存锁被占用或处于 `--fresh` / `--stable` 时自动回退本次目录全冷编。
- 本机 Rust 测试入口（`test-tauri-shell.sh`、`crates/mds-ble/scripts/test-mds-ble.sh`）在未显式设 `CARGO_TARGET_DIR` 且非 `--fresh`/`--stable` 时，默认按子工程分桶复用 `<git-common-dir>/matchsticks-cargo-target/<bucket>`（受 Cargo 原生文件锁保护，局部修订 ADR-0034 中「不跨工作树共享可写构建目录」条款；SwiftPM `.build` 与图标缓存仍留在各自工作树，或通过复用单一干净 `validate-beta` 工作树实现热命中）。
- Windows Actions 工作流为 Swift `.build` 与 `crates/mds-ble` Cargo 依赖及 `target` 启用固定 SHA 的 `actions/cache@v4`，不拆分额外 job 以避免增加 Windows runner 计费分钟。

### 3. 本机温控与测试期构建减负

- 新增 `scripts/build-tuning.sh` 统一控制编译器并发与调度优先级：macOS 默认均衡档为 `jobs = min(6, max(2, hw.ncpu / 2))` 与 `nice -n 10`（可通过 `MATCHSTICKS_DS_BUILD_JOBS` / `MATCHSTICKS_DS_BUILD_NICE` 覆盖；Linux / Windows CI 默认不限核不降权）。降权仅作用于编译器与纯离线工具，绝不作用于被测 App、模拟器或实时性能回归进程。
- `scripts/build-app.sh` 新增 `--host-arch-only`（仅编当前宿主架构），供 `test-update.sh` 与 `test-background-performance.sh` 的本地测试副本使用；默认打包、正式发版与 `test-e2e.sh` 保持完整 universal（`arm64 + x86_64`）+ DMG。
- `scripts/test-background-performance.sh` 支持 `MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS`（硬下限 ≥ 30s，独立运行默认 180s + 5s 尾段不变）。`validate-all.sh` 在常规 `beta` 全量默认传 `60`（App Nap 通常 10–30s 触发，60s 仍完整执行 50Hz / UI 停顿 / 看门狗 / ≥10 采样资源门禁），在 `--stable` 与 `--fresh` 保持完整 `180` 秒。
- 缩短验证等待轮询间隔：Actions 状态轮询默认由 30s 调至 10s，dispatch 等待与端口重试由 15s/10s 调至 5s/2s；仍遵守不自动重试失败的 GitHub 纪律。

### 4. `DSCoreTests` 三车道分片并行与离线验证热点优化（阶段 2）

- `Tests/DSCoreTests/main.swift` 增加 `--supports-lanes` 能力声明与 `MATCHSTICKS_DRIVER_STAION_TEST_LANE=all|pure|isolated|fixed-port`、`MATCHSTICKS_DRIVER_STAION_TEST_SHARD=<i>/<N>`（均 fail-closed，非法值退出 64）：
  - **默认 fail-closed 归入 `fixed-port`**：任何新增套件未显式标记时自动按固定端口车道在锁内串行执行；固定端口（`1110/1150/1740/12730–12732`）、`DSClient`/`CoreBridge`/`RadioProbe`、`UserDefaults`/`LanguageManager` 及对微秒级线程停机敏感的竞态压测（`#268` 与 `matchRoomMultilinkTCPStopRace`）均留在 `fixed-port`。
  - **纯内存计算车道（`pure`）**：仅包含零真实 socket、零线程停机竞态、100% 确定性的纯内存计算与离线复核套件（225 组：P0/P1/P2/P4 矩阵与离线复核、MatchRoom 内存回环/BLE/编解码/多路纯状态、RoomBenchEvidence、手柄映射、诊断队列等）。
  - **临时端口隔离车道（`isolated`）**：仅包含零固定端口、使用 `127.0.0.1:0` 临时端口与 `UUID()` 隔离目录/管道的回环套件（NT4 回环、MatchRoom 传输/发现/多路非竞态 TCP、AI Phase 1/2 独立内核/CLI/IPC/无头回归）。
  - `scripts/test-core.sh` 在全量模式且检测到 `--supports-lanes` 时按顺序分三段执行：**① 锁外 `pure` 并行**（`MATCHSTICKS_DS_CORE_WORKERS`，默认 ≤ 4 路，Mac 附带 `nice -n 10`）→ **② 锁外 `isolated` 并行**（`MATCHSTICKS_DS_ISOLATED_WORKERS`，Mac/Windows 默认 ≤ 4 路、≤ 4 核 Linux 默认 ≤ 2 路，且完全不与 `pure` 的高 CPU 负载重叠，消除小核主机线程调度饥饿）→ **③ 拿固定端口锁串行跑 `fixed-port`**，最后汇总总 checks / 总 PASS 套件，仍执行 `checks ≥ 10000` 与 `PASS 套件 ≥ 200` 全量下限。重套件按 4 路与 2 路双均衡 LPT 槽位映射，数学上保证全部分片互不重叠且并集严格等于全量。
- 热点纯算法优化（零断言缩减、语义逐字节一致）：
  - `IndPureSHA1` 消除每 64 字节的堆数组分配，并与 `P1IndSHA` 同进程共享单次源码树身份扫描，消除重复全仓库 SHA-1；
  - `P1IndCRC` 改用独立 256 项查表实现（同多项式 `0x82F63B78`，仍独立于生产 `DSCore.CRC32C`）；`P1IndHex` / `indBytesToHex` / `indHexToBytes` 改用静态 ASCII UTF-8 查表；
  - `EvidenceValue` 与 `IndStrict.signedInt64` 直接检查 `NSNumber.objCType` 单字节而非每次构造 `String`；
  - `IndEventJSONL.parse` / `IndAssertionRecord.parseJSONL` / `P1IndJSON.parseJSONLStrict` 在无空行时使用 `[...]` 单次 `JSONSerialization.jsonObject` 快路径，遇任何异常自动回退逐行解析以保留精确行号与规则码；
  - `IndTraceRecorder.setField` 改为 O(1) 索引快路径，`IndMatrixRunner.buildBundle` 故障时间线改为 O(N) 索引映射。

### 5. Mac 端 UI / 离线脚本提速与纯离线并发波次（阶段 3）

- `scripts/test-ui.sh` 与 `scripts/test-star-link.sh` 接入 `scripts/build-tuning.sh` 并在 `swiftc` 上启用 `-j <jobs>` + `nice -n 10`。`test-ui.sh` 在 `validate-all.sh` 刚完成 `swift build` 后经 `MATCHSTICKS_DS_SKIP_PREBUILD=1` 跳过重复 `swift build`，并在非 `--fresh` 时按源码内容与工具链版本 SHA-256 缓存 `.build/uitest/libDSCore.dylib` 与 `.build/MatchSticksDriverStaionUIStateTests`（任一源码改动即自动重编）。
- `TestSettingsSuite.deleteAll()`（`DSCoreTests` 与 `MatchSticksDriverStaionUITests` 两份保持同步）与 `scripts/ui-test-data-isolation.sh` 的登记簿清理改为最多 8 路并发调用 `defaults delete` + 删 plist，保持逐域经 `cfprefsd` 清理与延迟复核语义不变。
- `scripts/validate-all.sh` 的 Mac 端将白名单内的 21 个纯离线隔离脚本放入受控并发波次（`MATCHSTICKS_DS_MAC_WAVE_JOBS`，默认 3 路，按耗时降序调度），逐脚本保留退出码与 `#386` stderr 吞错检查；固定端口、GUI 与 `test-background-performance.sh` 观测窗（及任何未来新增未入白名单的脚本）严格串行独占运行。

## 后果

- 所有安全断言、三端同 SHA 核对、静音与内建屏约束、`--fresh` / `--stable` 全冷编与完整 185s 后台性能门禁保持不变。
- 三平台常规验证由 34–46 分钟（多会话冲突时 60–90+ 分钟）大幅收敛，固定端口锁冲突窗口压缩一个量级，本机笔记本编译与测试峰值核数与热量受控。
