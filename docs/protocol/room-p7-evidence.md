# room-p7 证据格式与判定契约

> `scripts/room-p7/` 的证据格式（`room-p7-plan` / `room-p7-device` / `room-p7-report` 等，格式版本 1）。
> 服务于 ADR-0031 的 P7：六台实体电脑、真实网络。本文件只约束「工具读什么、怎么判」，不改 DSCore 协议实现。
> room-bench（5A，本机多实例）与 MatchRoomInd 的证据思路这里沿用：先看证据站不站得住，再数使能包；
> 四切点键名、退出码 0/1/2/3、窗口终点取下一次武装（含）都与它们一致。

## 1. 目录布局

```
<证据目录>/plan.json                     六机验证计划，也是身份与版本的基准
<证据目录>/devices/<编号>/device.json    匿名编号、平台、角色、构建版本与完整提交 SHA、时钟域
<证据目录>/devices/<编号>/events.jsonl   本机单调时钟事件序列，一行一条
<证据目录>/devices/<编号>/integrity.json 采集端留下的完整性凭据
<证据目录>/prober/P0/prober.json         探针机（可选）
<证据目录>/prober/P0/probe.jsonl         每次 ping 的发出与收到时刻，记在探针机自己的时钟上
<证据目录>/manifest.json                 导入后登记的全部文件、大小与 SHA-256
<证据目录>/report.json / report.txt      分析器输出，不算证据，不进清单
```

导入只保留每台的三个约定文件，别的东西不拷。`manifest.json` 由导入端生成；`report.*` 由分析器生成。

## 2. plan.json

| 字段 | 说明 |
|---|---|
| `format` / `version` | `room-p7-plan` / `1` |
| `testRunID` | 本次运行标识。六台的 device.json 与 integrity.json 必须写同一个值 |
| `synthetic` / `seed` | 合成样本标记与测试种子。合成样本永远不进真实实体通过统计 |
| `app` | 统一的 `{version, commitSHA}`，SHA 必须是完整 40 位 |
| `scenarioSet` / `scenarioIds` | `adr0031-p7-v1` 与场景列表 |
| `scenarios[]` | `{id, instance, repeats, seed, conditions}`；执行过的条目另带 `run`、`actions[]` |
| `devices[]` | 六台，恰好 1 名房主（`memberID` 1）与 5 名成员（2–6） |
| `alignment` | `{method, maxUncertaintyMs, maxDriftPpm, maxExtrapolateS, probeIntervalS}` |
| `params` | 实验参数，每项 `{value, source, scope, ratified}`。来源照写，不替用户定值 |
| `window` | 可选的计划起止时间 `{start, end}`（ISO 8601）。实际起止以证据里的 `scenario` 事件为准 |

设备条目：`label`（匿名编号 D1–D6，不是主机名）、`kind`（`ds` 或 `robotObserver`）、`role`、`memberID`、
`platform`（`family` 为 macOS / Windows / Linux，`version` 为系统版本）、`bluetoothRole`（peripheral / central / none）、
`interfaces`（ethernet / wifi / bluetooth 三个布尔）、`clock`（`domain`、`probeDomain`）、`evidenceDir`。
成员的蓝牙角色必须与房主相反：方向 A = 房主 Peripheral、成员 Central；方向 B 相反。

## 3. device.json

`label`、`kind`、`role`、`memberID`、`platform`、`app`（这台实际跑的构建与完整 SHA）、`bluetoothRole`、`interfaces`、
`clock`、`capturedAt`、`synthetic`、`testRunID`。导入时逐项与 plan.json 比对，任何一项不符整台拒绝，不拷任何文件。

## 4. events.jsonl

每行一个对象：`seq`（从 1 起连续递增）、`t`（纳秒整数，单调不减）、`type` 与该类型的字段。
`t` 取 `DispatchTime.uptimeNanoseconds` 这个域：macOS 上不受 NTP 调速，但睡眠期间不走，采集端发现时钟异常要写 `clockAnomaly`。
字段类型不对、缺字段、未知类型都会被记下来：前两种让整台证据不可用，未知类型只标记、不参与判定。

| type | 字段 | 说明 |
|---|---|---|
| `scenario` | `id` `instance` `state`=begin/end | 场景边界。`instance` 必须是正整数（≥ 1；`0` 或负数按非法事件字段处理）。分析器按它切片，按序号切，不按时间切。同一个 (id,instance) 只能各出现一次 begin/end（begin 在前、end 在后，不嵌套、不交错、不重叠、记录结束时不留未闭合）；六台标记必须一致；不一致或残缺的分析结果不得 PASS |
| `clock` | `domain` `probeDomain?` | 事件时钟域；探针若用另一个时钟域要写 `probeDomain` |
| `clockAnomaly` | `detail` | 采集端自己发现的时钟异常 |
| `probe` | `id` `dir`=rx/tx | 探针 ping 在本机的收到与回包时刻 |
| `anchor` | `ref` `refTimeNs` `errNs` `src` | 外部时间参考：`src` 取 ntp / ptp / gps / common-signal，误差 ±`errNs` |
| `iface` | `kind` `available` | 这个场景启用了哪些链路 |
| `link` | `peer` `kind` `inst` `state` `reason?` | 链路状态：connecting / available / down / protocolConflict；`inst` 是同类链路的代次 |
| `room` | `state` `role` `memberID` `attachmentID` | outside / joining / inRoom / reconnecting |
| `station` | `member` `station` `revision` | 权威站位；`station` 为 null 表示未分配 |
| `ready` | `member` `ready` `revision` `source`=host/local | 权威 Ready（host）与本机同意（local） |
| `state` | `revision` `fp` `matchID` `phase` | 本机采纳的权威状态 |
| `match` | `state` `matchID` `reason?` | 本机局次：idle / armed / running / finished / aborted；`reason` 用 ADR-0024 的原因码 |
| `key` | `key` `scope` | 按键：space / return / backspace；foreground / global |
| `latch` | `latched` `source` `origin` `incidentSeq` | 锁存变化。解除只允许 `manualReset`；`network` 记下来就是严重失败 |
| `safety` | `output` `reason` | 本机安全输出变化：disable / estop / enable / none |
| `controlOut` | `enabled` `mode` `estop` `ctlSeq?` | 发往机器人的控制包；`ctlSeq` 用来与机器人侧观测对号 |
| `presence` | `peer` `state` `evidence` | 对端在线判定：online / offline / unknown，及依据 |
| `robotLink` | `connected` `robotEstop` `watchdogTripped` `txHz` `rxHz` `lossStreak` | 机器人控制链路采样（E 类） |
| `robotObs` | `enabled` `estop` `mode` `watchdog` `ctlSeq` | 机器人侧看到的控制字（E 类，由 robotObserver 设备提供） |
| `discovery` | `state` `attempt` | 发现：start / hit / stop / fail |
| `leakScan` | `scope` `frames` `hits` | 抓包端对单播凭证泄漏的审计结果（E 类） |
| `badFrame` | `link?` `action` `detail?` | 损坏帧：rejected 才合规，accepted 是漏检 |
| `note` | `text` | 自由备注，不参与判定 |
| `msg` | 见下 | 普通消息与急停事件的收发记录 |

`msg`：`dir`（tx / rx）、`kind`、tx 带 `links[]`（实际发往的链路）与 `target`，rx 带 `link` 与 `dup` / `late` / `conflict`。
普通消息带 `sender`、`attachment`、`messageID`，即 ADR-0031 普通消息信封键的三个可记录部分（`membershipID` 按凭证对待，不进证据）。
急停事件带 `origin`、`incidentSeq`。`heartbeat` 另带 `hbSeq`、`echoSeq`、`revision`、`fp`。

## 5. integrity.json

`label`、`testRunID`、`files.events.jsonl`（`sha256`、`lines`、`bytes`）、`firstSeq`、`lastSeq`、`truncated`、`clockAnomalies`、`writtenAt`。
`truncated` 必须显式为 false。导入时与磁盘上的 events.jsonl 逐项核对，分析时再独立核对一次。

## 6. 隐私红线

证据与报告里不得出现：resumeToken、membershipID、真实主机名或机器标识、个人路径、设备硬件序列号、凭证、
IP / MAC 地址、私有网络信息、邮箱。导入与分析各做一次扫描（键名与值模式），命中即拒绝或判失败。
`platform.version` 允许形如版本号的字符串。设备只用匿名编号。

## 7. 时间对齐与跨机比较

不同电脑的单调时钟不能直接相减。每台设备的对齐证据收敛成一个偏移区间：参考时刻 ∈ [t + lo(t), t + hi(t)]。

- 可核实来源只有五种：`probe`（探针机往返）、`ntp`、`ptp`、`gps`、`common-signal`。房主时间轴、某台机器的墙钟不算。
- 相邻两次采样互相矛盾（区间不相交）记为时钟异常并分段，空档里的事件不做跨机比较。
- 本机时延在同一台机器的时钟上相减，不带对齐误差；跨机同步偏差始终以区间给出。区间骑在门禁线上判不了，记 INCONCLUSIVE。
- 没有可核实对齐时，跨机结论一律记未验证，不拿任何一台机器的时间顶替。

## 8. 判定语义

每项检查只有四种结果。`PASS` 需要证据盖得住；缺记录、盖不住、对不齐、设备不够都不得记 PASS。

| 总体判定 | 退出码 | 含义 |
|---|---|---|
| PASS | 0 | 计划里的场景全部执行，检查全部通过 |
| FAIL | 1 | 至少一项失败。安全类失败单列，别的指标全过也不能盖成通过 |
| INCONCLUSIVE | 3 | 没有失败，但有检查证据不足、记录盖不住或时间不可比较 |
| NOT_RUN | 3 | 没有失败也没有判不了的，但计划里有场景没执行 |

场景级：有失败就 FAIL，有判不了就 INCONCLUSIVE，全部检查都无从执行才是 NOT_RUN，其余 PASS。
个别检查项在某个场景里本来就没有东西可查（记 NOT_RUN），不算场景没执行，报告里照实列出。
负例场景（D09）期望 FAIL；它通过了同样算工具的问题。

不分场景的全局核对里，管「原始记录与报告对不对得上」的有：
- `safety.wholeRecord` 把每台的整份记录按同一组安全规则扫一遍（使能只出现在在房间且局次运行期间、停机之后零使能、
  锁存只由本机人工复位解除、同一个急停事件不再次锁存）。没打场景标记、标记打错、场景之间发生的违规一样判安全类失败。
- `evidence.unplanned` 核对证据里的场景标记是否都在计划里，并且每个观测到的 `instance` 都落在该场景计划 `repeats` 的 `1..repeats` 内。
  计划外的场景、超出 `repeats` 的实例（例如计划 `repeats=1` 却出现 `A04#2`）都记 INCONCLUSIVE 并点名，不悄悄跳过，也不当作合法执行。
- `evidence.boundaries` 逐台核对场景标记流：begin/end 成对、每个 (id,instance) 唯一、不嵌套、不交错、记录结束时无未闭合；
  各台**已成对识别**的实例序列参与跨机顺序比对（即使某台还有尾部未闭合/重复等边界问题，也不整台跳过；多数投票定参考，平票取含更小编号的一组）。没有场景标记记 NOT_RUN；有任何残缺或顺序分歧记
  INCONCLUSIVE，点名设备、场景#实例与问题（顺序不一致点名从第几个标记起分歧）。只切干净成对的标记：边界不可信的设备在该实例里不切片，
  由场景内 `evidence.coverage` 点名（INCONCLUSIVE）；分歧位置在该实例 begin 之后的设备不受连带，分歧点之前的场景实例仍可正常判 PASS。

`report.json` 记着它算出来时的清单摘要与各台 events 的摘要。`verify` 发现目录里已有报告时顺带比对，对不上就判报告过期（退出码 1）。

门禁分两类，报告里分别标注：ADR-0030 的量化门禁保留原文、出处与适用前提（蓝牙原型实机评估线，对 MSRM v2 的
以太网 / Wi-Fi 只作参考）；心跳周期、证明寿命、失联时限这些 ADR-0031 未核定的参数由计划显式给出，带来源与核定状态。

## 9. 生产观测接口接入清单

下面是分析器需要的采集与导出项。接入时只增加只读观测与落盘，不为工具方便改协议。

`Sources/DSCoreFFI/RoomP7EvidenceExporter.swift` 已提供线程安全、有界内存、纯 Swift SHA-256 的 format v1 只读记录器与原子导出器（落盘 `device.json` / `events.jsonl` / `integrity.json`，并与 `scripts/room-p7/room_p7.py` 的 `validate` / `import` / `verify` 完成跨校验）。下表区分「落盘采集器已提供事件类型与导出格式」与「生产运行链路尚未挂载上报钩子」的真实边界：

| 接口 | 现状 | 仍需补的 |
|---|---|---|
| 房间事件落盘 | `RoomP7EvidenceExporter` 已支持 `room` / `station` / `ready` / `state` / `match` 与 `scenario` 标记的单调时间戳落盘；生产 `MatchRoomBridge` 尚未挂载 | 在生产房间桥接只读回调挂载上报，不阻塞控制与网络线程 |
| 链路与消息日志 | `RoomP7EvidenceExporter` 已支持 `iface` / `link` / `badFrame` 与全部 16 类 `msg`（`dup` / `late` / `conflict`、信封键、无 `membershipID`） | 在生产多路适配器只读旁路接入事件记录 |
| 急停链路观测 | `RoomP7EvidenceExporter` 已支持 `key` / `latch` / `safety` 与急停 `msg` 事件 | 在安全适配层只读旁路接入按键、锁存与转发观测 |
| 心跳证明 | `RoomP7EvidenceExporter` 已支持 `heartbeat`（`hbSeq` / `echoSeq` / `revision` / `fp`）与 `presence` 事件 | 在心跳与在线判定更新处只读旁路接入 |
| 控制包时间戳 | `RoomP7EvidenceExporter` 已支持 `controlOut`（`enabled` / `mode` / `estop` / `ctlSeq`）；生产仍只有 `tickHook` / SessionRecorder | 将 `controlOut` 只读观测接到生产发送回调 |
| 发现耗时 | `RoomP7EvidenceExporter` 已支持 `discovery`（`start` / `hit` / `stop` / `fail`） | 在局域网 / 蓝牙发现起止点只读旁路接入 |
| 机器人侧观测 | `RoomP7EvidenceExporter` 已支持 `robotLink` 与 `robotObs` 事件格式及 `robotObserver` 设备类型 | 生产机器人链路采样与独立观察端接入 |
| 凭证泄漏审计 | `RoomP7EvidenceExporter` 已支持 `leakScan` 事件格式，并对写入文本做隐私红线拒收 | 抓包端单播凭证字节扫描接入 |
| 采集端完整性 | **已落地**：`RoomP7EvidenceExporter` 原子输出 `integrity.json`（纯 Swift SHA-256、字节数、行数、首末序号、`truncated` 截断上限标记、`clockAnomalies` 时钟异常计数），通过 `room_p7.py` 跨校验 | 后续如需防导入前整包重算篡改，再补采集端签名（见第 10 节） |
| 匿名身份导出 | **已落地**：`RoomP7EvidenceExporter` 原子输出 `device.json`（匿名 `label`、角色、成员号、三平台系统版本、构建版本与完整 40 位 SHA、接口、蓝牙角色与时钟域），拒绝主机名/UUID/凭证 | 由上层运行配置注入本次 `testRunID`、匿名编号与构建 SHA |
| 探针机 | `RoomP7EvidenceExporter` 已支持本机 `probe` / `anchor` / `clock` 事件记录 | 独立探针进程定时 ping 并写 `prober/P0/probe.jsonl` |

## 10. 已知限制

- 计划本身会被 `validate_plan` 核对：`analyze` 与 `verify` 装载 `plan.json` 后先跑 `validate_plan`（场景编号必须在场景矩阵内、
  同一编号不重复登记、实验参数为正且关系成立等），有任何问题即抛 `Fatal` 按「没法分析」退出码 2 并逐条打印原因，不进入场景判定。
- 完整性凭据与清单都是哈希。导入之后被改动能发现；导入前连凭据一起重算的改动发现不了，只能靠内容自洽性
  （比如「发出了急停却没有锁存记录」）兜底。真正要防这种篡改需要采集端签名，列入接入清单。
- 房主进程异常退出那一刻的本机失能，从房主自己的记录里核实不了，记 INCONCLUSIVE。要靠机器人侧看门狗观测（E04）。
- 合成样本只验证工具自己的逻辑，不能说明生产实现的行为。实体六机的结论只能来自真实证据。
