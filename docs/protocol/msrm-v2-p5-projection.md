# MSRM v2 P5：P2 汇聚器到只读状态契约的投影

本文是 ADR-0031 P5 的工程接口：把生产 P2 汇聚器的真实快照换算成 `RoomV2StateInput`，再由 `RoomStateViewBuilder.buildFromV2` 生成 `RoomStateView`（`schemaVersion = 2`）。实现只有 Foundation 与 DSCore 依赖，文件是 `Sources/DSCoreFFI/RoomV2StateProjection.swift`。

本轮只交付转换层和测试。`MatchRoomBridge` 仍走 `buildFromV1`，生产 v2 房间没有启用。

## 1. 入口

```swift
let projection = RoomV2StateProjector.project(aggregator, at: now, context: context)
projection.view          // RoomStateView，可直接编码为 JSON
projection.input         // 交给 buildFromV2 的输入，没有权威状态时为 nil
projection.hostFresh     // 成员端观察到的房主证据是否有效；房主端恒为 true
projection.diagnostics   // 不进入 JSON 的诊断列表
```

投影是纯函数。它不调用汇聚器的任何 mutating 接口（含 `poll`），不建链路，不收发报文，不碰机器人和安全门。`now` 必须与汇聚器的注入时钟同源。

## 2. 每个 P5 字段的真实来源

| 字段 | 来源 | 缺来源时 |
| --- | --- | --- |
| `roomID` / `localMemberID` | `aggregator.roomID` / `localMemberID` | — |
| `roomCode` | `context.roomCode`（汇聚器只保留 roomID） | `null` |
| `revision` | `confirmedState.revision` | 没有权威状态时整个视图为 `idle` |
| `updatedAtMs` | `context.wallClockMs`（Unix 毫秒） | `null` |
| `stale` | 成员端：到房主的证据失效；房主端恒 `false` | — |
| `members[]` | `confirmedState.assignments`，房主在前 | — |
| `device.deviceID` / `os` | 本机取 context；远端取 `peerDirectory` | `null` / `unknown` |
| `device.displayName` | 同上 | `#<memberID>` |
| `isHost` | `memberID == 1`，只认权威记录 | — |
| `station` | `localSnapshot` / `peerSnapshot(for:)`；不可观测成员取权威站位表 | `null` 表示未分配 |
| `ready` | 权威 `readyMembers`、快照 `isReady` 与在线性三者同时成立 | `false` |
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

## 6. 仍需 P3、P4 或宿主提供的数据

| 数据 | 提供方 | 说明 |
| --- | --- | --- |
| `roomCode`、本机与远端 `displayName` | P3 握手层 / 宿主 | Join 与 JoinAccept 带 displayName，汇聚器不保留 |
| 远端 `deviceID`、`os` | P3 握手层 / 宿主 | 现有 v2 报文不带；需要扩展协议或另行同步 |
| `wallClockMs` | 宿主 | 汇聚器只有单调时钟；缺了就全部 `null`，不要拿单调时钟顶替 |
| `localObservation` | `CoreBridge.roomLocalObservationLocked()` | 已有 |
| `localEmergency` | P4 `MatchRoomSafetyAdapter.localV2EmergencyInput()` | 提供 `originMemberID` / `incidentSequence`。注意 #583：该接口的 `updatedAtMs` 目前是开机单调毫秒，而投影会把它原样带进视图；接入时先把这个字段置 `nil`，或等 #583 修复后再直接传入 |
| `peerReports` | 桥接层 | 从 `.accepted(.safetyState)` 收集；事件键从 `.emergency(Incident)` 取 |
| `now` | 汇聚器的注入时钟 | 生产由 P3 提供 |

## 7. MatchRoomBridge 怎么接

接入点是 `MatchRoomBridge.renderLocked`，现在只调用 `buildFromV1`。等 P3 传输与 P4 桥接的运行接口稳定后：

1. 房间是 v2 时，取得该房间的汇聚器与它的时钟读数，构造一个 `RoomV2ProjectionContext`。
2. `localObservation` 用 `core.roomLocalObservationLocked()`；`localDeviceID` / `localOS` 用 `MatchRoomConfiguration` 里已有的值。
3. 远端身份目录与报告由会话层维护，每次渲染时传入。
4. `status.view = RoomV2StateProjector.project(...).view`，其余渲染路径不变。

`ds_core_room_view_json` 与 `pollJSON` 里的 `room.view` 自动跟随，C ABI 签名不变。诊断列表可以写日志，后续 UI 需要时再另立契约。

`RoomV2MemberInput.remoteEvidenceStale` 是本次新增的可选输入，默认 `false`。它让房主端能表达“某个成员自己失联了，它上次的机器人 / 急停报告只能算最后已知值”。`buildFromV2` 另有一处兼容修改：`roomCode` 为空串时输出 `null`。

## 8. 已知边界

- #580、#582：同一 attachment 的 JoinAccept 副本在新路径上无法重放或被拒。这是 P2 核心问题，投影层不掩盖也不接管。投影只反映汇聚器当前采纳的状态。
- `connecting` 链路状态：生产汇聚器不暴露 `registerConnecting`，目前不会产生该状态。投影已按四种状态映射，P3 暴露后自动生效。
- 成员端看不到其他成员的在线性，这是星形拓扑的事实，不是缺漏。
- 终结后的房间：`confirmedState` 是终止前最后采纳的状态，远端全部 `unknown`，路径随 P2 排空转入 `down`。桥接层应按 P2 约定退役房间对象。
- `buildFromV2` 对房主端不设 `stale`。房间终结由 `diagnostics.roomTerminated` 表达。
- 投影不校验调用方给的 `updatedAtMs`（`localEmergency` 与远端报告里的同名字段）是不是 Unix 毫秒，会原样带进视图。#583 修复前接入 P4 输入须先把它置 `nil`（见第 6 节）。

## 9. 测试

```bash
MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
MATCHSTICKS_DRIVER_STAION_TEST_ONLY=roomStatusContract \
swift run DSCoreTests
```

`RoomV2ProjectionTests.swift` 用生产汇聚器搭内存星形网络，报文经真实编码字节投递，心跳走真实回显证明。覆盖一房主五成员、站位与 Ready、单双三路、单路与全部退出、心跳过期、协议冲突、指纹不一致、房主失联、机器人独立、急停四态、UInt64 与成员号极值、空房间、身份切换、六视角星形拓扑、重复投影与只读性、静态守卫，以及 `buildFromV1` 的规范化 JSON 金样本。
