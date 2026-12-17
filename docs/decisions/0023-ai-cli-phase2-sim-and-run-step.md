# ADR-0023：AI 专用 CLI 第二阶段——无头宿主上的仿真控制与 `run-step` 原子试验

- 状态：已接受（Accepted；第 6 节「运行 → 收尾」的到点判据于 2026-12-17 由 [ADR-0026](0026-run-step-finishes-on-tick-count.md) 细化，其余不变）
- 日期：2026-12-08
- 关系：在 [ADR-0022](0022-ai-cli-core-and-ipc-contract.md) 的内核安全引擎、机器人侧 NT4 客户端与本机 IPC 之上开放对回环仿真器的控制；回环目标的核验与 [ADR-0016](0016-auto-sim-loopback-and-probe-session.md) 对齐。租约守卫、输入仲裁、`AIPolicy` 的判定规则不变。桌面宿主不接控制后端，真机权限不开放
- 编号核查：新建前检查全分支与并行工作树 `docs/decisions/`，最大号为 `0022`，本条取 `0023`；若合并撞号按先合入者保留

## 背景

第一阶段之后 AI 只能看。调参要在仿真里「改参数 → 跑试验 → 采曲线 → 判收敛 → 再迭代」。靠 AI 一问一答地续约，会把它思考的延迟带进控制环；一次试验的采样也不该依赖调用方中途往返。这一阶段做两件事：把控制开放给本机回环仿真器，再把一次试验做成宿主本地按 50 Hz 推进的原子原语。

## 决策

### 1. 范围

- 没有桌面宿主时，CLI 以 `Read-Only` 或 `Sim-Only` 运行。`Ask-Before-Act`、`Bench-Tuning`、`Full-Access` 这次不开放。
- 解除急停与修改策略照旧不在协议里。
- `NT4Server`、`MatchRoom*`、`DSModel`、`SafetyGate`、`DSClient` 的源码不改；控制面通过它们既有的接口办事。

### 2. 无头宿主与回环硬锁

无头宿主是同一套 IPC 协议的另一个宿主：独立端点（`ai-cli-headless.sock`，Windows 上是管道名加 `-Headless`）、独立令牌文件，权限在内核里钳到 Sim-Only（`AIHeadlessCeiling`）。

目标硬锁分三处，任何一处不成立都按真机对待：

- 只会拨一个地址。控制环的发送候选只有字面量 `127.0.0.1`，应答也只收这一个主机。别的主机一律 `DENIED_BY_POLICY non_loopback_target`，先于其他任何检查。`localhost` 是它的别名；`::1`、`127.0.0.2` 等其余回环写法明说不支持（`INVALID_ARGUMENT unsupported_loopback_host`），不悄悄换成别的地址。
- 每次请求都核验。每一个控制请求都按「配置目标 + 解析结果 + 实际对端」重新核验（`AIPolicyTarget.verify`），缺任何一样都不算回环。
- 控制环 fail-closed。`DSClient` 只收来自配置地址的应答，连不上就不发使能。

人工策略文件 `ai-headless-policy.json` 只读，宿主启动时读一次，AI 没有写它的接口。

- 文件读不出来或写得不对，按只读运行，`status.policySource` 带机器可读的原因。
- 档位高于 Sim-Only 的按 Sim-Only 执行，护栏与 Sim-Only 的默认值取交集；「允许真机」与两项维护操作在任何无头策略下都是关的。
- 审计落不了盘时拒绝一切控制（`UNAVAILABLE audit_log_unavailable`）。这时 `sim.start` 与 `enable` 都被拒，没有东西处在使能中；只有 `sim.stop` 照办。

守护进程是 `sim start` 找不到无头宿主时拉起的（只认 CLI 自己的可执行文件名，别的程序链进 `DSCore` 时不会去拉）。

- 空闲规则：没有会话，并且（仿真器没在跑，或权限已空闲撤权）满 60 秒退出。
- POSIX 上 `SIGINT` / `SIGTERM` 触发退出，退出时失能归零并摘端点。Windows 没有信号，靠空闲退出与会话结束。
- 外部仿真器作为子进程，标准输入接一条管道当生命线：守护进程一死，它读到文件结束自己退出。

### 3. 命令与 IPC 方法

| IPC 方法 | CLI | 参数 | 结果 |
|---|---|---|---|
| `sim.start` | `sim start` | `plant`、`seed`、`simulator`；或 `host` + `controlPort` + `ntPort`（挂到一个已经在跑的） | `simulator`、`alreadyRunning`、`connected`、`status` |
| `sim.stop` | `sim stop` | | `stopped` |
| `mode.set` | `mode set <mode>` | `mode`：`teleop` / `autonomous` / `test` | `status` |
| `enable` | `enable --duration <秒>` | `mode`、`duration` | `status`，其中 `lease.id` 用来续约 |
| `lease.renew` | （`enable` 内部） | `leaseId` | `status` |
| `disable` | `disable` | `reason`（只有持有者能用） | `disabled`、`byOwner`、`leaseId`、`lastEnd` |
| `input.set` | `input set` | `slot`、`axes`、`buttons`、`povs` | `status` |
| `input.clear` | `input clear` | `slot`（可选） | `status` |
| `nt.set` | `nt set <topic> <type> <value>` | `topic`、`type`、`value` | 写下去的值 |
| `practice.start` | `practice start` | `countdown`、`auto`、`teleop` | `status` |
| `practice.stop` | `practice stop` | | `stopped` |
| `run.step` | `run-step` | 见第 6 节 | 进度帧，最后一帧是报告 |

几条口径：

- 控制类方法只对挂了控制后端的宿主存在。桌面宿主（本阶段没有控制后端）答 `UNAVAILABLE control_backend_not_attached`；没挂目标答 `NOT_CONNECTED target_not_attached`，并附 `hint: run sim start first`。
- CLI 的控制类命令只连无头端点；读命令先问桌面宿主，再问无头宿主。给了 `--endpoint` 就只连它，也不替调用方拉守护进程。
- `nt set` 永远经宿主写。带了 `--host` 是 `INVALID_ARGUMENT direct_write_not_supported`，CLI 自己不拨任何服务器去写。
- 解析期就报得出的错先于用法错，用法错先于连宿主。策略拒绝不附用法。
- 控制类方法被策略或安全门拒绝时，失败帧里带上 `missing`（缺的是哪一项权限）。
- `sim.start` 幂等：同一份请求再发一次，返回在跑的那个；换了参数是 `EXCEEDED_LIMIT simulator_already_running`。

### 4. 失能与租约

失能只有一个入口，次序与桌面端一致：落上层使能位 → 虚拟输入归零 → 撤销或释放租约 → 同步补发 3 帧失能。

控制环每一拍取快照时都重算「此刻能不能使能」：使能位、租约还活着且就是这一份、链路在、机器人没报急停、看门狗没跳。所以即使控制面的节拍线程卡住，续约一超时控制环自己就把使能位摘掉。

- 一份租约一个会话。续约间隔取 `leaseIntervalSeconds`（默认 1 秒）；硬停点是请求时长加 1 秒，且不超过单次使能上限。
- 另一个会话的 `disable`、`practice.stop`、`sim.stop` 一律中止持有者。「停」永远不需要权限。
- `enable`、`practice.start`、`run.step` 都先过策略门、再判时长上限。只读档位下上限是 0，不先判策略的话拒绝会去说时长，而真正的原因是档位不让控制。

一次使能怎么结束，记在 `status.lastEnd` 与一条 `control.disable` 审计里：

| 怎么结束 | 错误码 | 原因标识 |
|---|---|---|
| 试验到点 / 持有者自己收尾 | 无 | `duration_elapsed` / `disabled_by_owner` |
| 持有者收到停机信号 | `ABORTED_BY_HUMAN` | 持有者给的原因，如 `stopped_by_signal` |
| 另一个会话 `disable` | `ABORTED_BY_STOP_REQUEST` | `disabled_by_stop_request` |
| 没有续约 | `TIMEOUT_AUTO_DISABLED` | `lease_renewal_overdue` |
| 一直续约但过了硬停点 | `TIMEOUT_AUTO_DISABLED` | `enable_duration_limit_reached` |
| 会话没了（进程被杀、IPC 断开） | `TIMEOUT_AUTO_DISABLED` | `session_ended` |
| 链路断了 | `NOT_CONNECTED` | `robot_connection_lost` |
| 机器人报急停 | `BLOCKED_BY_SAFETY_GATE` | `robot_reports_estop` |
| 练习赛被停 / 跑完 | `ABORTED_BY_HUMAN` / 无 | `practice_stopped` / `practice_finished` |

新增错误码 `ABORTED_BY_STOP_REQUEST`，退出码 18。

- 会话一断，宿主立刻失能，不等续约超时。阻塞中的 CLI 有三条停机路径：信号（自己先发 `disable` 再以 `ABORTED_BY_HUMAN` 退出）、被杀（宿主看到会话结束）、启动它的进程没了（POSIX 上看父进程是否换了）。
- 急停锁存后 `enable` 一律 `BLOCKED_BY_SAFETY_GATE robot_reports_estop`。协议里没有复位，只能人在机器人那边复位。
- 重试风暴沿用熔断器：10 秒窗口内第 6 次被拒之后进入 30 秒冷却（`RATE_LIMITED circuit_breaker_cooldown`）。冷却期内需要判定的请求一律被拒。
- 阻塞中的命令（`enable`、`practice start`、`run-step`）结束时，末帧带 `final: true` 与收尾之后的状态。

### 5. 虚拟输入与 NT4 写入

- `input.set`：6 个槽，每槽 12 轴、64 键、12 个 POV。每一拍都过策略限幅，由服务端裁剪，不信任 AI 自己限的幅。0.5 秒不刷新就归零。
- `nt.set` 的类型必须明写（`boolean`、`double`、`int`、`float`、`string`、`raw` 与 `double[]` 等数组），取值严格对类型：`int` 不收 1.5，`boolean` 不收 0，数组元素同一种类型且至多 4096 个，字符串与 `raw` 各至多 4096 字节。同一主题在一条连接里不得换类型。主题前缀白名单在控制面与 `NT4Client` 各判一次。
- 读回的字符串一律是不可信数据（`nt4.string`）。时间序列里字符串照此封装，`raw` 只记字节数，数组只记类型与个数。

### 6. `run-step`

一次调用是一份有界的试验，全程在宿主本地按 50 Hz 推进，续约由引擎每一拍自己完成，不依赖调用方中途往返。

请求：`mode`、`duration`、预置写入 `params`（至多 32 条，含阶跃）、`step`（使能的那一拍写下）、`settleTicks`（0 到 100 拍，缺省 50 拍）、`input`（整段保持的虚拟输入）、`topics`（至多 32 个）、`sampleIntervalTicks`（1 到 50）、`response` 与 `setpoint`（阶跃响应指标用）。

阶段：写预置 → 等待 → 使能并在 t=0 写阶跃 → 运行 → 收尾。

- 等待既是给参数生效的时间，也是给上一次试验留下的运动停下的时间。阶跃要从静止起步，就得等够。
- 采样按拍（`ticks % sampleIntervalTicks == 0`），使能的那一拍算第一个样本；节拍有抖动时样本个数不受影响，`t` 记实际经过的时间。另有三列每一拍都记的遥测：`batteryVolts`、`robotEnabled`、`axis0`。
- 一条序列至多 30000 个数值（最后一帧要装进 1 MiB 的单行），放不下在开始前就拒（`EXCEEDED_LIMIT series_budget_exceeded`）。
- 同一时刻只有一个试验。它进行期间，别的会话的使能、改模式、注入输入、写 NT4 都是 `EXCEEDED_LIMIT run_step_in_progress`。
- 所有终止路径都经过同一个收尾：先让控制面失能归零（同步），再交最后一帧。中止时最后一帧是失败帧，`data.result` 带上已经采到的序列。会话一断，宿主立刻中止，不等下一拍。

指标定义（`AIRunStepMetrics`，值类型、纯函数）：

| 指标 | 定义 |
|---|---|
| `riseTimeS` | 响应第一次到阶跃幅度的 10% 与 90% 的时间差；差值相对「设定值 − 初值」，到不了 90% 就没有 |
| `peak` / `peakTimeS` | 阶跃方向上走得最远的样本及其时刻（下调的阶跃看谷值） |
| `overshootPercent` | `max(0, 峰值的进度 − 1) × 100` |
| `settlingTimeS` | 设定值 ±2% 阶跃幅度的带，最后一次出带之后的第一个样本；从未出带为 0 |
| 稳态窗口 | 全程的最后 `min(1 秒, 20% 时长)` |
| `steadyStateError` | 窗口内均值 − 设定值，带符号 |
| `steadyStateErrorAbs` | 窗口内 `|y − 设定值|` 的均值 |
| 逐列统计 | `count`、`missing`、`min`、`max`、`mean`、`std`、`first`、`last`、`delta`、`rate` |
| 摘要 | `minimumBatteryVolts`、`enabledSamples`；采了视觉主题时另有 `latencyMsMean`、`latencyMsMax`、`droppedFramesDelta`、`estimateErrorMean`、`trackingErrorMean` |

数值保留到 1e-6，非有限值归零。

### 7. 两个被控对象

纯数学、定步长 20ms，随机数用 splitmix64：同一种子、同一串输入，在三个平台上逐位相同。

- PID：一阶惯性机构（增益 1、时间常数 0.25 秒），机器人代码里跑位置式 PID，输出限 ±1，积分限 ±1，量测噪声 σ = 0.002。只有比例项时有静差，加积分能消静差。
- 视觉：目标沿半径 1 米的圆周运动，相机流水线带缓冲（1 到 8 帧）、曝光（0.1 到 40 毫秒）与按 CPU 负载的丢帧。估计误差是与「采集那一刻真值」的差（噪声与模糊），跟踪误差是与「此刻真值」的差（再加延迟的滞后），排查时能分清是噪声问题还是延迟问题。

外部仿真器 `MatchSticksDriverStaionSim` 向后兼容地加了 `--nt-port`、`--plant`、`--seed`，并把标准输入当生命线；不给这些参数时行为不变。找不到它（或者点名要进程内的）就用进程内的仿真机器人，被控对象是同一份。

## 信任模型

- 与 ADR-0022 相同：本机 IPC 的前提是同一用户下的进程互信。策略文件防不了同一用户下的别的进程。
- 回环硬锁保证控制包只到 `127.0.0.1`。仿真器里没有执行机构，应答只来自被控对象的数学。
- 远端急停在仿真里只能经内核接口置位与清除，AI 在 NT4 上写不到它。
- 指标是量出来的数，不是收敛判定。判收敛仍由调用方负责。

## 已知限制与待确认项

1. Practice。ADR-0022 的护栏表只把 Practice 放在 Full-Access，所以无头默认策略拒绝 `practice.start`（`DENIED_BY_POLICY mode_not_allowed`）。人可以在策略文件里写 `level: simOnly` 并在 `allowedModes` 里点名 `practice`，目标仍是回环仿真器。要不要让 Sim-Only 默认带 Practice，待定。
2. 各项数值是暂定值：守护进程空闲 60 秒、缺省等待 50 拍、单次使能上限沿用 300 秒、序列预算 30000、主题与预置各 32 条、被控对象的常数。
3. 控制环只会拨 `127.0.0.1`，不支持 `::1`。
4. Windows 上没有 `SIGTERM`，守护进程只能空闲退出或随控制台结束；也不检测「启动自己的进程没了」，只靠会话结束那一条路。
5. 熔断冷却期内读请求也被拒（沿用 ADR-0022 的「一律 RATE_LIMITED」）。无头模式下这意味着 30 秒内连 `status` 都拿不到，是否放开只读待定。
6. DS 侧 `NT4Server` 不把发布者自己写的值回送给它。AI 新写的主题（机器人侧没人发布）宿主读不回；它的本地回调也只认 5 种标量。这是既有实现，本条未改；数组的线上编码在 `NT4Client` 一侧。
7. 外部仿真器的端口是先占再放，放开到它绑上之间有一个很短的空档。
8. 没有实测的部分：真实 ntcore / roboRIO 的 NT4 互操作。外部仿真器 `MatchSticksDriverStaionSim` 只在 macOS 上构建，端到端也只在 macOS 上跑过；Windows 与 Linux 上用的是进程内仿真器，外部那一条路在这两个平台上没跑过。真实桌面与真机归第三、四阶段。

## 验证

- `aiPhase2HeadlessCeiling`、`aiPhase2GuardrailIntersection`、`aiPhase2PolicyFile`：天花板钳制与护栏交集、策略文件的每一种写错。
- `aiPhase2SimPlant`：splitmix64 的已知输出、两个被控对象的解析对照、确定性与参数表。
- `aiPhase2RunStepMetrics`、`aiPhase2RunStepRequest`：指标定义逐项对照手算值，请求的每一种拒绝原因与名额。
- `aiPhase2LoopbackLock`：回环硬锁的判定，非回环目标在排队之前就被拒、不留状态。
- `aiPhase2MethodTable`、`aiPhase2CLIParsing`、`aiPhase2SchemaWording`、`aiPhase2HostWithoutControl`：只用第一阶段公开接口写下的协议契约，先红后绿。
- `aiPhase2HeadlessSimulator`、`aiPhase2HeadlessControl`、`aiPhase2HeadlessPolicy`：真实本机字节流上的仿真器起停与挂接、模式、使能与租约、人工停止、输入限幅与归零、NT4 写入、策略文件、审计。机器人一侧的状态直接从仿真机器人对象上读。
- `aiPhase2HeadlessRunStepPID`、`aiPhase2HeadlessRunStepVision`：两套调参闭环样例与最坏工况下的指标。
- `aiPhase2HeadlessAbort`：另一会话停、会话断开、仿真器停、机器人报急停与熔断、宿主停，每一条路都失能归零。
- `aiPhase2HeadlessCLI`、`aiPhase2HeadlessDaemon`：进程内的 CLI 对着进程内的宿主；守护进程的空闲与停机。
- `aiPhase2ProcessDaemon`、`aiPhase2ProcessKill`：真进程。`sim start` 自启守护进程、`SIGTERM` 一秒内退出；使能中的 CLI 被 `kill -9` 后机器人失能、输入归零并记为 `session_ended`；`SIGTERM` 下先失能再以 8 退出；另一个 CLI 的 `disable` 让它以 18 退出。
- `nt4ClientTypedWrites`：带类型的标量与数组写入，线上的字节与拒绝。
