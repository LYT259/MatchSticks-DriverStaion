# ADR-0033：固定端口验证的排队锁与打包产物复用

- 状态：已提出（随三平台验证提速集成合入）
- 日期：2026-12-29
- 关联：#604、#605；三平台验证入口与门禁仍按 [ADR-0003](0003-three-platform-validation.md)

## 背景

`scripts/port-lock.sh` 原先只靠 `mkdir` 加 1 秒轮询抢目录锁。锁释放时新启动的进程和排队很久的进程一起抢，后者可能连续超时（#604）。`test-core.sh`、`test-e2e.sh`、`test-update.sh` 把 Swift 编译和 DMG 制作都放在持锁期内，进一步拉长排队。`test-core.sh` 被 INT/TERM 打断时只放锁不收测试子进程，残留进程继续占固定端口（#605）。

## 决策

1. 锁本体仍是 `/tmp/matchsticks-driver-staion-fixed-ports.lock` 目录和里面的 `owner`（`<pid> <token>` 两字段）。同级目录 `${lock_dir}.queue` 存队列票，票号用原子 `mkdir` 递增分配，只有最小活票号去 `mkdir` 锁本体。新调用者之间按票号 FIFO；旧工作树仍直接抢同一锁目录，互斥不变，也不会形成两把互不认识的锁。队首以约 0.05s 轻量 `mkdir` 重试接管，减少被旧 1s 轮询插队；每 10 拍（约 0.5s）做一次带 `ps` 的队列与属主存活扫描，非队首以约 0.25s 间隔扫描排队状态。
2. `owner` 的 token 内嵌属主进程的 `lstart` 紧凑串（`LC_ALL=C ps -o lstart=`），判断存活时核对进程启动时间。`kill -0` 成功但启动时间不一致说明 PID 已复用，按死锁回收，不杀该 PID 上的现有进程。僵尸进程按已死处理；旧格式或手写的无启动时间 token 回退到原 `kill -0` 语义。
3. 回收死锁时用 `$lock_dir/reaping` 子目录做互斥占位并记录回收者 PID 与 token。活回收者的 `reaping` 不拆；死回收者只清 `reaping` 子目录，再用原子 `mv` 把旧 `owner` 移进 `reaping` 校验后删除，最后 `rmdir`。任何路径都不用 `rm -rf` 删锁目录，非持有者 token 不匹配就不动 `owner`。
4. 原有接口与超时语义不变：`matchsticks_test_port_lock_acquire [caller] [lock_dir]`、`matchsticks_test_port_lock_release`、`MATCHSTICKS_DS_TEST_PORT_WAIT`（默认 0 为非阻塞，仍允许回收 stale 锁；活锁冲突或超时返回 3）。库文件不修改调用方信号 trap；取消与退出靠调用方已有的 EXIT trap 调 `release`，`release` 同时清掉本进程尚未接管锁的队票。
5. 不占共享端口的构建准备移到锁前：
   - `test-core.sh` 先跑 `test-exit-guard.sh` 和编译再拿锁，锁内复查端口后跑探针与全量测试，放锁前先终止并 `wait` 本任务测试子进程（#605）。
   - `test-e2e.sh` 锁前打包（保留默认真实 DMG 构建作真实 `hdiutil` 回归）并拷入独立 `WORK`，锁内临近启动复查进程与端口（补 TCP 1740）再快照与启动。
   - `test-update.sh` 锁前生成测试密钥并做三次 `build-app.sh --app-only`，锁内复查端口后启动升级源、注入 `FEED_PORT` 与独立设置域并重签，再跑全部 leg，观测窗与安全门断言不变。
   - `test-background-performance.sh` 锁前完成构建，锁内只做预检与测量，避免重编译干扰测量；观测窗与报告阈值不变。
   - `test-tauri-shell.sh` 把 `tauri build` 与模拟器编译移到锁前，锁内只做端口预检与冒烟。
6. `scripts/build-app.sh` 默认行为不变（仍出 universal `.app`、签名、DMG、SHA256）。新增 `--app-only`（或 `MATCHSTICKS_APP_ONLY=1`）跳过 stage/DMG/SHA256，不碰已有 DMG 与 `SHA256SUMS`。SwiftPM 每次照常构建；因当前工具链对重复 `--product` 只取最后一个，按 product 分三次调用，只编 `MatchSticksDriverStaion`、`MatchSticksDriverStaionSim`、`MatchSticksDriverStaionCLI`，不连带编测试与台架 target，同一工作树 `.build` 共享对象缓存。图标 `AppIcon.icns` 与 `Assets.car` 是纯派生产物，键由四张原稿 PNG、图标脚本、本脚本内容哈希加 actool 路径、Xcode 版本、macOS build 号和主机架构算出，缓存在本工作树 `.build/app-icon-cache/`（不跨工作树共享可写目录）。命中前核对缓存内 `SHA256SUMS`；无论命中与否都跑原有 `assetutil` 深浅色变体硬门，再全新组装 `Info.plist`（版本、`SUPublicEDKey`、`SUFeedURL`、诊断地址）并调 `scripts/sign-app.sh` 重签、`codesign --verify --deep --strict` 复核。缓存命中不跳过编译检查、签名或版本/密钥核对，也不复用任何测试结论。
7. 计时与缓存记录统一为单行 JSON：stderr 打 `MDS_METRICS <json>` 前缀行；若设置了 `MATCHSTICKS_DS_METRICS_FILE` 再向该文件追加纯 JSONL。不写 stdout，输出失败一律 `|| true` 吞掉，不影响退出码与 stderr 吞错检查。

## 后果

- 编译与图标重活不再占着端口锁；队首按序接管，超时与取消都有界并清理本票。新旧工作树混跑仍互斥。
- `build-app.sh` 冷构建少编测试与台架 target，热构建走 SwiftPM 增量加图标派生缓存。各测试的版本、密钥、独立设置域、重签与签名验证全部保留；真实 DMG 打包仍由 `test-e2e.sh` 与默认 `build-app.sh` 覆盖。
- Windows Git Bash 与 Linux 的 `test-core.sh` 行为不变。锁只用 POSIX `mkdir`/`mv`/`rmdir`/`ps`/`kill`，不依赖 `flock`；Windows 真机 runner 与实体 Linux 的实测由合并后的统一全量验收覆盖。
