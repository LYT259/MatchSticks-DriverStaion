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

### 4. 后续演进（同决策分阶段实施）

- 第二阶段：拆分 `DSCoreTests` 的纯内存/临时端口套件（锁外分片并行）与固定端口套件（拿锁串行），并优化离线矩阵/验证器热点与测试编译优化选项。
- 第三阶段：收敛 Mac 端 `test-ui.sh` / `test-star-link.sh` 重复全量编译、`test-validation-scripts.sh` 夹具并行与纯离线测试脚本轻量分组并发（严格避开后台性能观测窗）。

## 后果

- 所有安全断言、三端同 SHA 核对、静音与内建屏约束、`--fresh` / `--stable` 全冷编与完整 185s 后台性能门禁保持不变。
- 多会话重复叠跑、Linux 无效 Sparkle 拉取与跨工作树 Rust 冷编大幅减少；本机笔记本编译峰值核数与热量受控。
