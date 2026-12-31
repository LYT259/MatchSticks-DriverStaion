# MSRM v2 显式门控运行时会话（RoomV2RuntimeSession）

本文记录 `Sources/DSCoreFFI/RoomV2RuntimeSession.swift` 的架构边界、门控语义、安全不变量，以及后续接入 `MatchRoomBridge` 的一步挂接方案。

当前桌面端生产默认路径仍为 v1（`MatchRoomBridge` 走 `MatchRoomHostTransport` / `MatchRoomClientTransport` 与 `RoomStateViewBuilder.buildFromV1`），未做任何改动。本会话引擎仅在显式开启门控时用于回环或局域网集成验证；真实 6 机跨平台混合组网、无线/蓝牙干扰与实体机器人台架验证均尚未执行。

## 1. 模块组成与依赖边界

`RoomV2RuntimeSession` 位于 `DSCoreFFI`，源码仅允许 `import Foundation` 与 `import DSCore`，把四块既有组件收拢到同一会话控制器：

| 层 | 复用组件 | 在会话中的职责 |
| --- | --- | --- |
| P3 多路传输与适配 | `MatchRoomMultilinkHostAdapter`、`MatchRoomMultilinkMemberAdapter`、`MatchRoomVersionedHostTransport`、`MatchRoomTCPMultilinkConnection` | 握手、多路路径管理、状态与心跳编解码、急停独立频道路由 |
| P4 本机安全状态机 | `MatchRoomSafetyAdapter`、`MatchRoomMultilinkSafetyPort` | 本机优先急停锁存、六类停机语义隔离、单向 `MatchRoomLocalSafetySink` 落点、显式人工复位 |
| P5 只读状态投影 | `RoomV2StateProjector.project(hostAdapter:...)` / `project(memberAdapter:...)` | 单锁原子只读快照投影为 `RoomStateView`（`schemaVersion = 2`），绝不写入或调用 `poll` |
| P7 可选证据采集 | `RoomP7EvidenceExporter` | 自动记录 `room`、`station`、`ready`、`state`、`link`、`presence`、`key`、`latch`、`safety` 与 `heartbeat` / `emergency` 消息事件，并支持原子导出 |

静态边界守卫禁止该文件引用 `DSClient`、`ControlWord`、`RadioProbe`、`MatchRoomBridge`、`CoreBridge`、系统 UI/网络框架以及任何远程复位或远程强制使能符号。

## 2. 显式门控（RoomV2RuntimeGate）

`RoomV2RuntimeSession.Configuration.gate` 默认值为 `.disabled`（fail-closed）：

- `.disabled`：`createHost`、`joinMember` 与所有链路接入一律抛出 `RoomV2RuntimeError.gateDisabled`，不开套接字、不启线程、不改安全态，`snapshotView()` 返回 `RoomStateView.idle`。
- `.experimentalLoopbackOrLAN`：仅在调用方显式指定时放行回环或局域网会话创建。会话默认使用 `127.0.0.1:0`（临时端口）与暂定实验超时参数，这些参数不是经真实网络核定的生产默认值。

## 3. 核心生命周期接口

- `createHost(...)`：校验门控与名称，启动房主 P3 适配器、可选 `MatchRoomVersionedHostTransport`，将 `MatchRoomSafetyAdapter` 切到房主全周期武装态。
- `joinMember(...)`：校验门控与端点，创建成员 P3 适配器，按需拨号首条 TCP 路径；收到 `joinAccept` 后自动激活成员安全态并同步站位。
- `connectMemberPath(...)` / `dropMemberPath(...)` / `dropAllMemberPaths()`：支持并联多条路径（如 Ethernet + Wi-Fi）及可控单路断开，不中断其余健康路径上的房间与局次。
- `poll(at:)`：推进 P3 适配器心跳与超时判定，并同步 P7 状态增量。
- `assignStation(_:for:)` / `setReady(_:)`：房主分配或变更站位自动清零该成员 Ready；`setReady(true)` 必须先通过 `MatchRoomSafetyAdapter` 与 `SafetyGate` 门禁。
- `startMatch(...)` / `abortMatch()` / `returnToLobby()`：最小赛程推进与房主中止入口。
- `triggerLocalSpaceEstop(scope:)` / `triggerLocalReturnDisable(scope:)` / `resetLocalEstop()`：停机键与本机显式人工复位入口。
- `snapshotProjection()` / `snapshotView()`：只读 P5 投影，返回 `RoomV2Projection` / `RoomStateView`。
- `exportP7Bundle(to:overwrite:writtenAt:)`：将已挂载的 P7 证据原子落盘为 `device.json`、`events.jsonl`、`integrity.json`。
- `stop()`：释放所有适配器、监听套接字与成员连接线程，调用 `safetyAdapter.destroyRoomSession()`；绝不解除已经存在的本机急停锁存。

## 4. 安全不变量与锁纪律

1. **Space 全场急停本机优先**：
   - 发起端按下 Space 时，`MatchRoomSafetyAdapter.triggerLocalRoomEmergency()` 先同步落完本机急停锁存与 `MatchRoomLocalSafetySink.applyLocalEmergencyLatchAndStop`，释放全部安全锁后，才经 `MatchRoomMultilinkSafetyPort` 在 P3 多路链路上扇出。
   - 房主中继端收到成员急停帧时，`MatchRoomMultilinkHostAdapter` 在向其他成员套接字写出转发帧之前先调用 `onEffects`，由本会话同步完成房主本机锁存与安全失能，再放行出站写出。
   - 绝无远程复位、远程解除锁存或远程强制使能入口；对端自报 `notLatched` 或房主下发普通快照永不解锁本机急停，只有本机显式调用 `resetLocalEstop()` 才能清除本机锁存。
2. **Return 与房主中止不升级急停**：
   - `triggerLocalReturnDisable()` 仅触发 `.localDisable` 本机失能并撤回 Ready，不锁存急停，不向房间发送急停帧。
   - `abortMatch()` 广播 `.abort` 并以 `.hostAbortedMatch` 中止本局，同样不锁存急停，不伪造全场急停。
3. **房主失联与过期态只读清 Ready（#611）**：
   - 成员端在房主断联或单调心跳/状态确认超时后，`snapshotProjection()` 返回 `hostFresh == false`、`view.stale == true`，并将全部成员的展示 `ready` 清零；全程不调用 `poll`，不修改底层 `confirmedState.readyMembers` 或 `localSnapshot`。
   - 房主失联归类为 `.roomLinkLoss`，绝不伪造急停锁存。
4. **单调钟与墙钟严格分域（#583）**：
   - `configuration.clock`（单调时钟）只供 P3 适配器、在线性期限与安全适配层读取；`configuration.wallClockNow`（Unix 墙钟）只供 P5 `updatedAtMs` 使用。墙钟倒退或返回 `NaN` 不影响在线性与安全门，只让 `updatedAtMs` 输出 `null`。
   - P7 事件记录传 `at: nil`，由 `RoomP7EvidenceExporter` 在其内部锁内采集单调时间戳，避免多线程并发写出导致跨线程时间戳倒置。
5. **锁序零反转**：
   - `stateLock` 只保护纯内存元数据，绝不在持有 `stateLock` 时调用 P3 适配器、TCP 传输、P4 安全适配层或 P7 磁盘导出。

## 5. MatchRoomBridge 显式门控接入状态

`Sources/DSCoreFFI/MatchRoomBridge.swift` 已完成显式门控接入，`CoreBridge.swift`、`CABI.swift` 与桌面 UI 保持零改动，生产默认路径仍为 v1：

1. **Fail-closed 默认门控**：`MatchRoomConfiguration.v2Gate` 与 `MatchRoomBridge.init(configuration:v2Gate:)` 均默认 `.disabled`。门控关闭时不创建 `RoomV2RuntimeSession`，所有 `v2_*` 命令直接返回结构化错误 `v2GateDisabled`，v1 行为与响应字段零变化。
2. **零破坏性 JSON 命令扩展**：通过既有 `MatchRoomBridge.perform(_:jsonArguments:)`（及 C ABI `ds_core_room_call`）暴露 15 条显式门控命令：`v2_host_create`、`v2_member_join`、`v2_member_add_path`、`v2_member_drop_path`、`v2_assign_station`、`v2_set_ready`、`v2_start_match`、`v2_abort_match`、`v2_return_to_lobby`、`v2_trigger_space_estop`、`v2_trigger_return_disable`、`v2_reset_local_estop`、`v2_poll`、`v2_export_p7_bundle`、`v2_stop`。`MatchRoomBridge.Operation.all` 保持 v1 原表不变，新增列表放在 `Operation.v2All`。
3. **严格互斥与锁序**：v1 与 v2 活跃会话互斥（分别拒返 `v1Active` / `v2Active`）。所有 `RoomV2RuntimeSession` 调用与投影采样均在 `core.lock` 与 `stateLock` 之外完成，桥接锁序维持 `operationLock → v2Session → core.lock → stateLock → transport.state`，零反转、零自死锁。
4. **只读视图与安全不变量**：v2 活跃时，`status`、`pollJSON` 与 `ds_core_room_view_json` 返回 P5 `RoomStateView`（`protocol = "msrm-v2"`、`source = "v2Authority"`），遵守 #611（房主断联或单调钟超时只读清展示 Ready，不改底层状态）与 #583（单调钟与墙钟严格分域）；`v2_trigger_space_estop` 经 `CoreBridgeRoomSafetySink` 本机优先锁存后再扇出且无远端复位；`v2_trigger_return_disable` 仅本机失能；`v2_stop` 绝不解除本机急停锁存。
5. **未完成边界**：回环验证见 `Tests/DSCoreTests/MatchRoomBridgeV2Tests.swift`；桌面端默认切到 v2、真实 6 机跨平台混合组网与实体 roboRIO / SystemCore 台架验证仍未执行。

## 6. 当前验证范围与未验证边界

已在本机回环覆盖（`Tests/DSCoreTests/RoomV2RuntimeSessionTests.swift`，`inIsolatedLane`）：

- 门控默认关闭 fail-closed 行为与静态导入/安全边界守卫；
- 3 节点真实 `127.0.0.1:0` TCP 入房、站位、Ready、安全报告与 P5 双视角投影；
- 成员双路径（Ethernet + Wi-Fi）并联期间单路断开不断局、不误停；
- 成员 Space 急停的本机优先顺序、3 节点全员锁存及远端无法复位/强制使能；
- Return 本机失能与房主中止本局不升级急停；
- 房主断联与未 `poll` 过期态只读清展示 Ready（#611）及单调钟/墙钟分离（#583）；
- 真实回环会话自动采集并导出 P7 证据包，经离线自检与 `scripts/room-p7/room_p7.py validate` 校验通过。

尚未验证（明确留待后续阶段）：

- 真实 6 台异构电脑（macOS / Windows / Linux）混合组网与多路无线/蓝牙链路切换；
- 实体 roboRIO / SystemCore 台架上的真实使能、Space 全场急停停车时延与断联恢复；
- `MatchRoomBridge` 桌面端正式切换与 UI 联调。
