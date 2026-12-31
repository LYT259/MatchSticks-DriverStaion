# MSRM v2 P5：P2 汇聚器到只读状态契约的投影

本文是 ADR-0031 P5 的工程接口：把生产 P2 汇聚器的真实快照换算成 `RoomV2StateInput`，再由 `RoomStateViewBuilder.buildFromV2` 生成 `RoomStateView`（`schemaVersion = 2`）。实现只有 Foundation 与 DSCore 依赖，文件是 `Sources/DSCoreFFI/RoomV2StateProjection.swift`。

本轮交付 P3 单锁原子快照到 P5 投影的只读转换层和回归测试。`MatchRoomBridge` 仍走 `buildFromV1`，桌面端生产 v2 房间尚未切换启用。

P3 传输适配（PR #596，[msrm-v2-transport.md](msrm-v2-transport.md)）已补齐单锁原子只读接口 `projectionSnapshot()`，P5 可直接投影 `MatchRoomMultilinkHostAdapter` 与 `MatchRoomMultilinkMemberAdapter`，不再需要经逐项访问器拼凑快照（见第 1、6、7 节）。

## 1. 入口

```swift
// 方式一：直接投影生产 P2 汇聚器
let projection = RoomV2StateProjector.project(aggregator, at: now, context: context)

// 方式二：从 P3 房主 / 成员适配器单锁原子采样并投影
let hostProjection = RoomV2StateProjector.project(
    hostAdapter: host,
    localObservation: localObservation,
    localDeviceID: localDeviceID,
    localOS: localOS,
    wallClockMs: wallClockMs,
    localEmergency: localEmergency,
    peerReports: peerReports,
    reportLifetime: reportLifetime
)
let memberProjection = RoomV2StateProjector.project(
    memberAdapter: member,
    localObservation: localObservation,
    localDeviceID: localDeviceID,
    localOS: localOS,
    wallClockMs: wallClockMs,
    localEmergency: localEmergency,
    peerReports: peerReports,
    reportLifetime: reportLifetime
)

// 方式三：先由适配器采集单锁原子快照，再投影（适合需要先查终结原因或复用快照的场景）
let snapshot = host.projectionSnapshot()
let snapProjection = RoomV2StateProjector.project(snapshot, context: context)

projection.view          // RoomStateView，可直接编码为 JSON
projection.input         // 交给 buildFromV2 的输入，没有权威状态时为 nil
projection.hostFresh     // 成员端观察到的房主证据是否有效；房主端恒为 true
projection.diagnostics   // 不进入 JSON 的诊断列表
```

投影与 `projectionSnapshot()` 均严格只读。它们不调用汇聚器或适配器的任何写入接口（含 `poll`），不建链路，不收发报文，不碰机器人和安全门。直接传汇聚器时，`now` 必须与汇聚器的注入时钟同源；经 P3 适配器投影时，`now` 在同一把内部锁内直接取自适配器时钟，仅用于在线性与时效判定，绝不写入 `updatedAtMs`。

## 2. 每个 P5 字段的真实来源

| 字段 | 来源 | 缺来源时 |
| --- | --- | --- |
| `roomID` / `localMemberID` | `aggregator.roomID` / `localMemberID` | — |
| `roomCode` | `context.roomCode`（P3 适配器持有；汇聚器只保留 roomID） | `null` |
| `revision` | `confirmedState.revision` | 没有权威状态时整个视图为 `idle` |
| `updatedAtMs` | `context.wallClockMs`（Unix 毫秒） | `null` |
| `stale` | 成员端：到房主的证据失效；房主端恒 `false` | — |
| `members[]` | `confirmedState.assignments`，房主在前 | — |
| `device.deviceID` / `os` | 本机取 context；远端取 `peerDirectory` | `null` / `unknown` |
| `device.displayName` | 同上 | `#<memberID>` |
| `isHost` | `memberID == 1`，只认权威记录 | — |
| `station` | `localSnapshot` / `peerSnapshot(for:)`；不可观测成员取权威站位表 | `null` 表示未分配 |
| `ready` | 权威证据有效且 `readyMembers` 含该成员；有快照时还要求快照 `isReady` 与在线性同时成立（见第 3 节） | `false` |
| `presence.state` | 本机 `online`；远端按第 3 节规则 | `unknown` |
| `presence.evidence` | `localDirect` / `freshHeartbeat` / `hostReport` / `staleReport` / `unavailable` | — |
| `presence.updatedAtMs` | `lastFreshPeerAt` 经墙钟锚点换算 | `null` |
| `roomLinks[]` | `pathSnapshots(for:)`；同一对端同一类型只留状态最好的一代实例 | 不可观测成员为空数组 |
| `robot`（本机） | `localObservation.robotCommState`；介质取 `localRobotLinkKind` | 介质 `unknown` |
| `robot`（远端） | `peerReports[id].robot` | `unknown` / `unavailable` |
| `emergency`（本机） | `localObservation.localEstopLatched` 或 `context.localEmergency` | 事件键为 `null` |
| `emergency`（远端） | `peerReports[id].emergency`；对端失联或报告超时效时为 `unknown` + `staleReport`，保留 `lastKnownState` 与事件键 | `unknown` / `unavailable` |

## 3. 在线性怎么判

规则与 `MatchRoomMultilinkAggregator.poll` 完全一致，只是只读，不引入新的超时参数。对 `presence == online` 的对端依次检查：

1. 至少一条 `available` 路径，否则 `offline`（`allLinksLost`）。
2. `lastFreshPeerAt` 存在且距今小于 `timings.peerTimeout`，否则 `offline`（`heartbeatExpired`）。
3. `lastStateAt` 存在且距今小于 `timings.stateConfirmationTimeout`，否则 `offline`（`stateUnconfirmed`）。

`presence == unknown`（心跳新鲜但状态指纹与已采纳权威状态不一致）映射为 `unknown`。`presence == protocolConflict` 同样映射为 `unknown`，冲突原因保留在 `diagnostics` 与链路状态里。

本机条目恒为 `online` / `localDirect`。本机在不在，是直接事实，不随房主失联变化。

Ready 的来源只有一处：已确认的权威状态。房主端的权威在本机，恒有效。成员端的权威证据就是到房主的证据，`hostFresh` 为 false 时（房主失联、路径全断、指纹不一致、房间终结），任何成员都不再输出 Ready。没有本地快照的第三方成员不再沿用旧的 `readyMembers`；本机也一样，汇聚器的 `localReady` 要到 `poll` 才清，视图不等它，所以 poll 前后一致。这只改视图，不替汇聚器清 Ready（#611）。`buildFromV2` 另有一道兜底：`hostFresh` 为 false 时一律输出 `false`，即使调用方仍把 `ready` 传成 true。

桌面 v1 也遵守这一约定（#629）。成员进入 `hostLost` 或 `rejoining` 后，`buildFromV1`、SwiftUI 和 Tauri 将本机与远端的 Ready 都显示为未准备，保留原快照。

## 4. 星形拓扑下各视角能看到什么

- 房主：每名成员的在线性、路径、站位与 Ready 都有来源。
- 成员：只有房主和本机有直接观测。其他成员的站位与 Ready 取自权威状态，在线性、路径、机器人与急停没有来源，一律 `unknown`，不虚构链路。
- 每条链路的两端必有一端是观察者本机。

## 5. 远端报告的可信条件

P2 汇聚器把 `safetyState` 作为 `.accepted` 透传而不保存，报告由调用方从 `.accepted` 效果里收集后经 `peerReports` 交回。`RoomV2PeerReportInput(safetyReport:at:)` 可直接由 P1 `SafetyReport` 构造。

报告是否仍然可信：

- 可观测对端：对端必须在线。给了 `reportLifetime` 时，报告还须在时效内。
- 不可观测对端（成员端看非房主成员）：只有显式给出 `reportLifetime` 且报告在时效内才采信。

`reportLifetime` 没有默认值。正式数值等真实网络测量后核定，在那之前传 `nil`。

## 6. P3、P4 与宿主数据归属

| 数据 | 提供方 | 现状 |
| --- | --- | --- |
| 一致只读快照（`role`、`roomID`、`roomCode`、`localMemberID`、`now`、`timings`、`confirmedState`、`localSnapshot`、`peerSnapshots`、`pathSnapshots`、`terminationReason` / `terminated`、`isStopped`、`localDisplayName`、`memberDisplayNames`） | P3 适配器 `projectionSnapshot()` | 已提供。房主端捕获全部成员的 `peerSnapshots` / `pathSnapshots` 及握手登记的 `memberDisplayNames`；成员端捕获 `.host` 的快照与路径以及本机显示名；全部在同一把内部锁内原子读取、零写入 |
| 本机 `displayName` | P3 适配器或宿主 | 成员适配器已从构造参数 `displayName` 带入快照；房主适配器支持可选 `localDisplayName`，调用方也可在投影入口显式覆盖 |
| 远端 `displayName` | P3 握手层（房主侧） / 宿主目录（成员侧） | 房主适配器在入房与重连握手提交后自动记录并随 `projectionSnapshot()` 流出，被拒绝或回滚的握手不入表，`removePeer` 同步清理；v2 `JoinAccept` 不携带其他成员名称，成员侧需由调用方经 `peerDirectory` 提供，缺省回退 `#<memberID>` |
| 远端 `deviceID`、`os` | 需扩展协议或另行同步 | 现有 v2 报文不带，未提供时保持 `null` / `unknown`，绝不凭名称猜测 |
| `wallClockMs` | 宿主 | 汇聚器与适配器时钟均为单调时钟；缺了就全部 `null`，绝不拿 `snapshot.now` 顶替 |
| `localObservation` | `CoreBridge.roomLocalObservationLocked()` 或 P4 `localRoomObservation()` | 已有 |
| `localEmergency` | P4 `MatchRoomSafetyAdapter.localV2EmergencyInput()` | 提供 `originMemberID` / `incidentSequence`；#583 已修复（PR #637），该接口 `updatedAtMs` 已改由墙钟生成，不可换算时返回 `nil` |
| `peerReports` | 桥接层 | 从 `.accepted(.safetyState)` 收集；事件键从 `.emergency(Incident)` 取。P3 的 `MatchRoomMultilinkSafetyPort` 只搬运 `Incident`，不保存报告 |

## 7. MatchRoomBridge 怎么接

接入点是 `MatchRoomBridge.renderLocked`，目前仍只调用 `buildFromV1`，桌面端生产 v2 房间切换尚未启用。后续接入时：

1. 房间是 v2 时，直接调用 `RoomV2StateProjector.project(hostAdapter:...)` 或 `RoomV2StateProjector.project(memberAdapter:...)`（内部通过 `projectionSnapshot()` 一次完成单锁原子采样）。
2. `localObservation` 用 `core.roomLocalObservationLocked()`；`localDeviceID` / `localOS` 用 `MatchRoomConfiguration` 里已有的值；`wallClockMs` 用宿主当前 Unix 毫秒；`localEmergency` 取自 P4 `MatchRoomSafetyAdapter.localV2EmergencyInput()`。
3. 远端安全报告与补充身份目录由会话层维护，每次渲染时经 `peerReports` / `peerDirectory` 传入。
4. `status.view = projection.view`，其余渲染路径不变。

`ds_core_room_view_json` 与 `pollJSON` 里的 `room.view` 自动跟随，C ABI 签名不变。诊断列表可以写日志，后续 UI 需要时再另立契约。

`RoomV2MemberInput.remoteEvidenceStale` 是可选输入，默认 `false`。它让房主端能表达“某个成员自己失联了，它上次的机器人 / 急停报告只能算最后已知值”。`buildFromV2` 对空串 `roomCode` 输出 `null`。

## 8. 已知边界

- 桌面运行时仍停留在 v1：`MatchRoomBridge` 尚未切到 v2 适配器，本轮只补齐 P3 到 P5 的只读快照与投影接口。
- #580、#582：同一 attachment 的 JoinAccept 副本在新路径上无法重放或被拒。P3（PR #596）已在汇聚器加入确认历史与副本去重（`acceptInitialJoin`、`joinAcceptHistory`），两单仍待独立验收。投影层只反映汇聚器当前采纳的状态，不掩盖也不接管。
- `connecting` 链路状态：生产汇聚器不暴露 `registerConnecting`，目前不会产生该状态。投影已按四种状态映射，P3 暴露后自动生效。
- 成员端看不到其他成员的在线性，这是星形拓扑的事实，不是缺漏。
- 终结后的房间：`confirmedState` 是终止前最后采纳的状态，远端全部 `unknown`，路径随 P2 排空转入 `down`。`projectionSnapshot()` 保留 `terminationReason` / `terminated = true`，投影会在 `diagnostics` 输出 `.roomTerminated(reason)`，桥接层应按 P2 约定退役房间对象。
- `buildFromV2` 对房主端不设 `stale`。房间终结由 `diagnostics.roomTerminated` 表达。
- 投影不校验调用方给的 `updatedAtMs`（`localEmergency` 与远端报告里的同名字段）是不是 Unix 毫秒，会原样带进视图；适配器自身的单调时钟 `snapshot.now` 绝不会写入 `updatedAtMs`。

## 9. 测试

```bash
MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
MATCHSTICKS_DRIVER_STAION_TEST_ONLY=roomStatusContract \
MATCHSTICKS_DS_TEST_PORT_WAIT=600 \
bash scripts/test-core.sh
```

`RoomV2ProjectionTests.swift` 覆盖两组真实生产路径：

- **P2 汇聚器内存星形网**：初次入房经生产 `acceptInitialJoin`、重连经 `acceptRejoin`，报文经真实编码字节投递，心跳走真实回显证明。覆盖一房主五成员、站位与 Ready、单双三路、单路与全部退出、心跳过期、协议冲突、指纹不一致、房主失联、机器人独立、急停四态、UInt64 与成员号极值、空房间、身份切换、六视角星形拓扑、重复投影与只读性、静态守卫，以及 `buildFromV1` 的规范化 JSON 金样本。
- **P3 适配器单锁原子快照直连 P5**：驱动真实 `MatchRoomMultilinkHostAdapter` 与 `MatchRoomMultilinkMemberAdapter` 经注入通道完成多成员入房与 Ready、显示名自动传播与失败握手隔离、`removePeer` 目录清理、房主失联在 `poll` 前后同步清 Ready（#611）、单路丢失与全断重连恢复、协议冲突终结快照与 `stop()` 停止快照、单调时钟与墙钟严格分离（#583）、重复只读投影零写入零副作用、以及 `onEffects` 内重入读取无死锁与静态守卫。

#611 另有一组契约兜底回归：`buildFromV2` 在 `hostFresh = false` 时的规范化 JSON 钉成金样本，同一份文本分别喂给 SwiftUI 与 Tauri 两个界面的适配器（`Tests/MatchSticksDriverStaionUITests/PracticeRoomTests.swift`、`app/web/tests/practice-room.test.mjs`），三处读的是同一份契约。
