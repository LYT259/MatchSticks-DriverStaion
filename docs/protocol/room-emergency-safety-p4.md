# 联机房间全场急停与 P4 安全适配接口说明（ADR-0031）

本说明记录 [ADR-0031](../decisions/0031-multiplayer-room-multilink-and-emergency.md) Stage P4 的独立安全状态模型、本机安全适配接口与验证边界。当前仅完成离线状态机、可控时钟六节点仿真与本机回环验证，未启用正式生产控制路径，未连接真实机器人。

## 分层与静态守卫

| 层 | 源文件 | 职责与守卫边界 |
| --- | --- | --- |
| 纯协议域急停状态机 | `Sources/DSCore/MatchRoomSafetyIncident.swift` | 事件键 `(roomID, originMemberID, originMembershipID, incidentSequence)` 校验、独立去重历史、重连补送与对端急停只读视图。仅 `import Foundation`，禁止控制字、`DSClient`、`SafetyGate`、套接字、线程及任何远程复位/清除/强制使能接口。 |
| P4 本机安全状态机与适配层 | `Sources/DSCoreFFI/MatchRoomSafetyAdapter.swift` | 全局 Space 策略（建房/入房成功即生效）、本机优先执行顺序、六类停机语义隔离、本机人工复位边界、`CoreBridge` 安全落点与 P5 只读投影。仅 `import Foundation` 与 `DSCore`，禁止在安全锁内调用网络发送，无任何使能置真入口。 |

既有 `CoreBridge.swift`、`MatchRoomBridge.swift` 与 `MatchRoom*.swift` 的静态守卫全部保留，并在 `MatchRoomProtocolTests.swift` 与 `MatchRoomSafetyAdapterTests.swift` 中新增急停语义层与锁纪律负样本自检。

## 本机优先与锁纪律

1. 锁顺序严格固定为 `actuationLock` → `safetyLock`，`safetyLock` 只保护纯内存状态。
2. 任意在房成员按下全局或前台 Space（建房或入房成功后即生效，不依赖开赛、倒计时、房主身份、站位、Ready 或参赛名单）：
   - 先在短锁内记录急停锁存、中止本机局次、清 Ready 并生成独立事件键；
   - 随后同步执行既有本机安全落点（`CoreBridge.triggerEstop()`：落失能、置 `estop=true`、切断 AI 租约、中止 Practice 与联机局次并同步补发失能帧）；
   - 释放全部锁后，再将出站事件交给多路传输端口（默认后台异步队列，网络阻塞、慢成员、慢日志或 UI 回调均不拖延本机停机）。
3. 房主收到首个有效成员急停时遵守同一顺序：先完成自身本机锁存与安全失能，再在锁外向在房成员转发。
4. 有效急停在普通 `messageID`、`revision`、Ready 与局次过滤之前独立处理；重复副本幂等忽略，不产生多余状态变化，绝不解除锁存。
5. 本机人工复位（`performManualLocalReset()`）仅限本机显式触发，不发网络消息，保留去重与补送历史；复位过程中若并发到来新急停，按 fail-closed 重新锁存。
6. 房间对象销毁后拒绝旧 `roomID` 事件，绝不自动解除本机既有急停锁存。

## 六类停机语义隔离

| 语义（`MatchRoomStopSemantic`） | 本机失能与中止 | 清 Ready | 锁存本机急停 | 发全场急停 | 说明 |
| --- | --- | --- | --- | --- | --- |
| `localDisable`（Return） | 是 | 是 | 否 | 否 | 仅停本机，不改变既有锁存状态 |
| `hostAbortedMatch`（房主中止） | 是 | 是 | 否 | 否 | 中止当前局次，不伪造急停 |
| `roomGlobalEmergency`（Space 全场急停） | 是 | 是 | 是 | 发起端/房主转发 | 全员独立人工复位，无远程复位 |
| `roomLinkLoss`（全链路失联/超时/房主崩溃） | 是 | 是 | 否 | 否 | 重连保持未 Ready、禁续旧局；远端视图退化为 `unknown` / `staleReport` |
| `localSafetyGateLoss`（安全门失效） | 是 | 是 | 否 | 否 | 看门狗、全局停机监听丢失、回环豁免失效、生命周期或机器人断联 |
| `robotReportedEmergency`（机器人回传急停） | 是 | 是 | 否 | 否 | 沿用 ADR-0018 阻断使能，不与 Space 全场急停混用 |

## 并行模块协同接口

- **MSRM v2 P1 协议与编解码（`MatchRoomMultilinkProtocol` / `MatchRoomMultilinkCodec`）**：已直接复用 P1 线缆编码与数据结构，不另造消息格式；`MatchRoomMembershipID`、`MatchRoomEmergencyIncident` 与 `MatchRoomEmergencyPeerState` 提供与 P1 类型的逐字节无损互转，`encodeMSRMv2WireFrame()` / `decodeMSRMv2WireFrame(...)` 直接调用 `MatchRoomMultilinkCodec`，`MatchRoomSafetyAdapter` 提供 `receiveMSRMv2EmergencyIncident(...)`、`receiveMSRMv2WireFrame(...)`、`localMSRMv2SafetyReport(...)` 与 `recordPeerMSRMv2SafetyReport(...)`。
- **MSRM v2 P2 多路汇聚器（`MatchRoomMultilinkAggregator` / `MatchRoomMultilinkPathRegistry`）**：已正式对接 P2 汇聚器效果与出站路由：`MatchRoomEmergencyLinkKind` 与 `MatchRoomMultilinkPath.Kind` 1:1 映射，`MatchRoomSafetyAdapter.consumeMultilinkEffects(...)` 按两阶段（本机急停/安全失能/清 Ready/房间退役先落完，释放全部安全锁后再按原序交出 `.enqueue` 出站帧）消费 `MatchRoomMultilinkEffect`，`triggerLocalEmergency(through:at:outboundSink:)` 与 `dispatchOutbound(_:through:at:outboundSink:)` 在本机安全完成后于锁外接入 `MatchRoomMultilinkAggregator.send(.emergency(...))` 与 `incidentReplayBatch(...)`。后续 P3 真实 TCP/BLE I/O 仅需在两阶段外部完成 socket 读写，不改动本层安全语义。
- **P5 只读状态契约（`RoomStatusContract.swift`）**：通过 `localV2EmergencyInput()`、`peerV2EmergencyInput(for:)`、`localRoomViewEmergency()`、`localRoomObservation()` 与 `readOnlySafetySnapshot()` 输出只读状态；UInt64 标识全部编码为十进制字符串，完全隔离期间明确标为 `partitionedLocalOnly`，不伪造远端收到急停。
- **独立安全回归**：`MatchRoomSafetyAdapter` 支持注入可控时钟、自定义 `MatchRoomLocalSafetySink` 与可阻塞的 `MatchRoomEmergencyTransportPort`，同时提供对接真实 `CoreBridge` 的 `CoreBridgeRoomSafetySink`。

## 时间字段与时钟域

ADR-0031 第 4 节：跨电脑单调时钟不能直接比较，单调时间不能当时间戳。适配器因此持有两把分别注入的时钟，各管一件事（Issue #583）。

| 时钟 | 默认来源 | 注入口 | 只用来做什么 |
| --- | --- | --- | --- |
| 单调时钟 | `DispatchTime` 的开机运行时间（秒），与 `MatchRoomSystemClock` 同源 | `now:` | `currentClockSeconds`；期限、顺序类调用方 |
| 墙钟 | `Date().timeIntervalSince1970`（Unix 秒） | `wallClockNow:` | 三个只读投影里的 `updatedAtMs` |

对外时间戳只有一个来源：

| 字段 | 产生处 | 时钟域 | 取值规则 |
| --- | --- | --- | --- |
| `localV2EmergencyInput().updatedAtMs` | 本机急停观测 | 墙钟，Unix 毫秒 | 观测时刻的墙钟 |
| `peerV2EmergencyInput(for:).updatedAtMs` | 远端急停观测 | 墙钟，Unix 毫秒 | 观测时刻的墙钟；从未登记的对端或状态未知时为 `nil` |
| `localRoomObservation().updatedAtMs` | 本机机器人与锁存观测 | 墙钟，Unix 毫秒 | 观测时刻的墙钟 |
| `localRoomViewEmergency().updatedAtMs` | 上者的 P5 视图字符串 | 墙钟，Unix 毫秒 | 同 `localV2EmergencyInput()` |
| `currentClockSeconds` | 单调时钟读数 | 开机以来的秒 | 不是时间戳，不得写进任何对外时间字段 |
| `triggerLocalEmergency(through:at:)` / `dispatchOutbound(_:through:at:)` 的 `at` | 调用方传入 | 调用方汇聚器的单调时钟 | 心跳期限、重放与去重，与 `MatchRoomMultilinkAggregator` 同源 |

规则：

- 墙钟读数是 NaN、无穷、负数，或乘 1000 后超出 UInt64，一律按契约输出 `nil`（视图里是 `null`）。不退化成 `0`，那是 1970 年；也不做 `UInt64(...)` 转换，避免陷阱。
- 墙钟前跳、后跳或系统校时，`updatedAtMs` 忠实跟随。它是展示时间戳，可以倒退；任何锁存、失能、去重、转发和 Ready 门禁都不读它。
- 墙钟只在三个只读投影里读取，且在所有安全锁之外。静态守卫盯着这两条，并有负样本自检。
- 桌面 v1 的 `CoreBridge` 与 `MatchRoomBridge` 共用 `MatchRoomConfiguration.wallClockNow`，按相同规则记录 Unix 毫秒（#628）。首次本机观测前沿用房间时间。观测时墙钟无效则输出 `null`，读取视图不会刷新时间。心跳和倒计时仍用单调时钟。

## 实测范围与未验证边界

本轮已在离线单机环境通过以下软件与回环验证：

- 纯协议域校验与去重、静态守卫与负样本自检（`matchRoomSafetyBoundary`、`matchRoomSafetyIncidentPure`）；
- 本机优先顺序、阻塞传输与慢回调隔离（`matchRoomSafetyLocalPriorityOrdering`）；
- 六节点多路场景：未分配/未 Ready/倒计时/非参赛旁观者/赛后触发、三路重复、并发触发、高普通序号下的低序号急停、单路退出与全路丢失、房主崩溃、完全分区与双向重连补送（`matchRoomSafetySixNodeScenarios`）；
- 本机人工复位去重保留、同源乱序、房间销毁保持锁存、多线程复位与急停竞态压测（`matchRoomSafetyManualResetBoundary`）；
- 六类停机语义、停机键真值表、真实 `CoreBridge` + `DSClient` 回环 NI 应答器与 `AISimRobot` 人类 Space 最高停机权限（`matchRoomSafetyStopSemanticsAndCoreLoop`）；
- P4 → P5 `RoomStateViewBuilder.buildFromV2` 只读投影与 JSON 契约（`matchRoomSafetyReadOnlyContract`）；
- 时间域：默认时钟与分别注入、墙钟前跳 / 后跳、极端与无法换算的读数、本机锁存 / 远端锁存 / 未知 / 离线 / 复位 / 机器人回传急停下的输出、混乱墙钟下安全结果逐项相同、P5 JSON 与 C ABI、墙钟不进安全锁的静态守卫（`matchRoomSafetyWallClockDomain`）；
- P1 MSRM v2 真实 50 字节急停线缆帧编码/解码、普通高序号消息不吞低序号急停、畸形帧/错房间 fail-closed、重连线缆补送、`SafetyReport` 单向只读隔离，以及 MSRM v2 线缆帧经 `CoreBridge` 驱动本机回环 NI UDP 实发失能急停帧（`matchRoomSafetyMSRMv2WireIntegration`）；
- P2 `MatchRoomMultilinkAggregator` 与 P3 回环 TCP（`MatchRoomVersionedHostTransport` + `MatchRoomMultilinkHostAdapter` / `MatchRoomMultilinkMemberAdapter` + `MatchRoomMultilinkSafetyPort`）正式对接：六节点真实三路汇聚与先本机后转发顺序、单路 `linkDown` 与全链路/心跳超时隔离、`hostAborted` 与失联语义隔离、`clearReady` / `roomTerminated` 保持锁存、`incidentReplayBatch` 重连补送与人工复位保留去重历史、真实 P2 汇聚器经 `CoreBridge` 驱动本机回环 NI UDP 实发失能急停帧，以及真实 P3 回环 TCP 成员按 Space 触发房主经 `consumeMultilinkEffects` 锁存急停（`matchRoomSafetyP2AggregatorBridge`）。

以下项尚未验证，不得将本轮仿真或回环急停结果表述为真实机器人已物理停止：

- 与 MSRM v2 真实 TCP / BLE 线缆适配器合流后的跨机多路实测；
- 正式桌面 UI 与生产控制路径接线；
- 真实操作系统后台全局按键权限、实体多机六节点长跑、以及实体 roboRIO / 机器人台架的物理停车与看门狗时延验收（归 ADR-0031 P6 / P7）。
