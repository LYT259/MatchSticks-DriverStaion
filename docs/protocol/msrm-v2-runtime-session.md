# MSRM v2 显式门控运行时会话（RoomV2RuntimeSession）

本文记录 `Sources/DSCoreFFI/RoomV2RuntimeSession.swift` 的架构边界、门控语义、安全不变量，以及后续接入 `MatchRoomBridge` 的一步挂接方案。

当前桌面端生产默认路径仍为 v1（`MatchRoomBridge` 走 `MatchRoomHostTransport` / `MatchRoomClientTransport` 与 `RoomStateViewBuilder.buildFromV1`），未做任何改动。本会话引擎仅在显式开启门控时用于回环或局域网集成验证；真实 6 机跨平台混合组网、无线/蓝牙干扰与实体机器人台架验证均尚未执行。

## 1. 模块组成与依赖边界

`RoomV2RuntimeSession` 位于 `DSCoreFFI`，源码仅允许 `import Foundation` 与 `import DSCore`，把四块既有组件收拢到同一会话控制器：

| 层 | 复用组件 | 在会话中的职责 |
| --- | --- | --- |
| P3 多路传输与适配 | `MatchRoomMultilinkHostAdapter`、`MatchRoomMultilinkMemberAdapter`、`MatchRoomVersionedHostTransport`、`MatchRoomTCPMultilinkConnection`、`MatchRoomMultilinkBLEBridge` | 握手、TCP 以太网 / Wi-Fi 与实验性 BLE 三链路管理、状态与心跳编解码、急停独立频道与 BLE 队首优先路由 |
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
- `connectMemberPath(...)` / `dropMemberPath(...)` / `dropAllMemberPaths()`：支持并联多条 TCP 路径（如 Ethernet + Wi-Fi）及可控单路断开，不中断其余健康路径上的房间与局次。
- `enableHostBLEBridge(driver:config:)` / `attachHostBLEBridge(_:...)` / `attachHostBLEPeer(_:...)` / `disableHostBLEBridge()`：房主端在双层门控下挂载实验性 `MatchRoomMultilinkBLEBridge`，与 TCP 监听并行组成三链路融合，`stop()` 时自动停机并释放。
- `connectMemberBLEPath(driver:config:)` / `connectMemberBLEPath(bridge:...)` / `dropMemberBLEPath(_:)`：成员端并联接入或单独断开 `.bluetooth` BLE 桥接路径，与既有 TCP 路径共用 `RoomV2MemberPathHandle`。
- `poll(at:)`：在不持 `stateLock` 的前提下推进全部活跃 BLE 桥的适配器状态检测、超时维护与分片冲刷，并按心跳节流推进 P3 适配器状态机与 P7 增量采集。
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
   - `stateLock` 为纯叶子锁，只保护纯内存元数据，绝不在持有 `stateLock` 时调用 P3 适配器、TCP 传输、BLE 链路桥/连接、P4 安全适配层或 P7 磁盘导出。

## 4b. 实验性 BLE 链路桥与三链路融合（TCP 以太网 + TCP Wi-Fi + BLE）

`RoomV2RuntimeSession` 已在双层 fail-closed 门控下接入 `MatchRoomMultilinkBLEBridge`，不引入任何平台蓝牙框架（`CoreBluetooth` / `zbus` / `WinRT`），也不影响桌面 v1 默认路径：

1. **双层 Fail-Closed 门控**：
   - 会话门控 `RoomV2RuntimeGate` 默认 `.disabled`；未显式设为 `.experimentalLoopbackOrLAN` 时，全部 BLE 桥接接口直接抛出 `RoomV2RuntimeError.gateDisabled`，不触发任何驱动调用。
   - BLE 配置 `RoomV2BLEBridgeConfiguration.gate` 默认 `.productionDisabled`；即使会话门控已开启，未显式传入 `.experimentalBridgeOptIn`（或已按该门控构造的桥实例）仍返回 `.gateDisabled`。
   - 房主 BLE 桥仅在角色为 `.host` 时放行，成员 BLE 路径仅在角色为 `.member` 时放行；适配器非 `.poweredOn` 或参数非法一律拒绝。
2. **三链路融合与无缝容灾**：
   - 房主侧 `enableHostBLEBridge` / `attachHostBLEBridge` 与 TCP 监听并行运行，入站对端完成 `onPeerConnected` 时自动派发并挂接 `.bluetooth` 端点（亦支持 `attachHostBLEPeer` 预挂接）。
   - 成员侧可通过 `connectMemberBLEPath` 在已有 TCP 以太网、TCP Wi-Fi 基础上并联第三条 `.bluetooth` 路径；双 TCP 全部断开后，房间、进行中的局次、心跳与安全报告经 BLE（含 20B 最小降级 MTU BT-SAR 分片）继续存活，P5 投影如实呈现 `.bluetooth` 活跃状态。
3. **安全不变量全继承**：
   - **#688 急停可达性**：仅剩 `.bluetooth` 活跃路径的对端即使处于 `.unknown` 修订确认态，仍留在房主 Space 急停 `.relayToMembers` 扇出目标中；同时 P5 投影仍按 #611 清除该对端展示 Ready 并标旧安全报告。
   - **队首抢占与零远端复位**：Space 急停严格先完成本机锁存与安全落点再扇出，进入 `MatchRoomMultilinkBLEBridge` 后抢占排队中的批量帧优先发送；远端复位与 `notLatched` 报告永不解锁本机急停；Return 本机失能绝不锁存急停或广播急停。
   - **故障隔离**：BLE 适配器 `.poweredOff` / `.unauthorized` / 断链或 `disableHostBLEBridge()` 仅将 `.bluetooth` 置为 `.down`，绝不伪造急停事件，也不中断健康 TCP 路径；当 BLE 为唯一剩余链路且断开时，成员端诚实退化为 `.offline` / `stale = true` 并清零展示 Ready（#611）。
4. **P7 证据自动记录**：
   - BLE 启用、适配器状态切换、链路建立/断开、恶意/损坏分片拒收，以及经 `.bluetooth` 收发的心跳与急停消息都会自动写入已挂载的 `RoomP7EvidenceExporter`，通过 `scripts/room-p7/room_p7.py validate` 校验。

## 5. MatchRoomBridge 显式门控接入状态

`Sources/DSCoreFFI/MatchRoomBridge.swift` 已完成显式门控接入，`CoreBridge.swift`、`CABI.swift` 与桌面 UI 保持零改动，生产默认路径仍为 v1：

1. **Fail-closed 默认门控**：`MatchRoomConfiguration.v2Gate` 与 `MatchRoomBridge.init(configuration:v2Gate:)` 均默认 `.disabled`。门控关闭时不创建 `RoomV2RuntimeSession`，所有 `v2_*` 命令直接返回结构化错误 `v2GateDisabled`，v1 行为与响应字段零变化。
2. **零破坏性 JSON 命令扩展**：通过既有 `MatchRoomBridge.perform(_:jsonArguments:)`（及 C ABI `ds_core_room_call`）暴露 15 条显式门控命令：`v2_host_create`、`v2_member_join`、`v2_member_add_path`、`v2_member_drop_path`、`v2_assign_station`、`v2_set_ready`、`v2_start_match`、`v2_abort_match`、`v2_return_to_lobby`、`v2_trigger_space_estop`、`v2_trigger_return_disable`、`v2_reset_local_estop`、`v2_poll`、`v2_export_p7_bundle`、`v2_stop`。`MatchRoomBridge.Operation.all` 保持 v1 原表不变，新增列表放在 `Operation.v2All`。
3. **严格互斥与锁序**：v1 与 v2 活跃会话互斥（分别拒返 `v1Active` / `v2Active`）。所有 `RoomV2RuntimeSession` 调用与投影采样均在 `core.lock` 与 `stateLock` 之外完成，桥接锁序维持 `operationLock → v2Session → core.lock → stateLock → transport.state`，零反转、零自死锁。
4. **只读视图与安全不变量**：v2 活跃时，`status`、`pollJSON` 与 `ds_core_room_view_json` 返回 P5 `RoomStateView`（`protocol = "msrm-v2"`、`source = "v2Authority"`），遵守 #611（房主断联或单调钟超时只读清展示 Ready，不改底层状态）与 #583（单调钟与墙钟严格分域）；`v2_trigger_space_estop` 经 `CoreBridgeRoomSafetySink` 本机优先锁存后再扇出且无远端复位；`v2_trigger_return_disable` 仅本机失能；`v2_stop` 绝不解除本机急停锁存。
5. **未完成边界**：回环验证见 `Tests/DSCoreTests/MatchRoomBridgeV2Tests.swift`；桌面端默认切到 v2、真实 6 机跨平台混合组网与实体 roboRIO / SystemCore 台架验证仍未执行。

## 6. 当前验证范围与未验证边界

已在本机回环覆盖（`Tests/DSCoreTests/RoomV2RuntimeSessionTests.swift` 与 `Tests/DSCoreTests/RoomV2RuntimeSessionBLETests.swift`，均在 `inIsolatedLane`）：

- 门控默认关闭 fail-closed 行为（含 BLE 双层门控）与静态导入/锁序/安全边界守卫；
- 3 节点真实 `127.0.0.1:0` TCP 入房、站位、Ready、安全报告与 P5 双视角投影；
- 成员双路径（Ethernet + Wi-Fi）并联期间单路断开不断局、不误停；
- 3 节点三链路融合（TCP Ethernet + TCP Wi-Fi + 实验性 BLE 20B/185B MTU 桥）：成员双 TCP 全部断开后经 BLE 无缝保活并由 P5 呈现 `.bluetooth` 活跃链路；
- 成员与房主 Space 急停的本机优先顺序、BLE 队首抢占批量帧、#688 `.unknown` 修订态对端（含 BLE-only）急停可达性、3 节点全员锁存及远端无法复位/强制使能；
- BLE 适配器 `.poweredOff` / `.unauthorized` / 断链仅标记 `.bluetooth` 离线且零伪造急停，以及 BLE-only 全断后的诚实离线与清 Ready；
- Return 本机失能与房主中止本局不升级急停；
- 房主断联与未 `poll` 过期态只读清展示 Ready（#611）及单调钟/墙钟分离（#583）；
- 真实回环与三链路混合会话自动采集并导出 P7 证据包（A01 / B01），经离线自检与 `scripts/room-p7/room_p7.py validate` 校验通过。

已完成两机无机器人实验验证（复用入口：`scripts/room-v2-cross-host.sh`，离线回归：`scripts/test-room-v2-cross-host.sh`，默认 `.disabled` 门控、必须显式传 `--experimental-opt-in`，零机器人使能、零 v1 默认路径改动）：

- **环境与角色**：在 1 台 macOS（arm64）与 1 台物理 Linux（Ubuntu 26.04 x86_64）间完成两轮真实 TCP 试验（同一提交基线 `a0b9ac33`）。第 1 轮为 macOS 房主 ↔ Linux 成员，经局域网双物理网卡（有线 + Wi-Fi）并行建链；第 2 轮为 Linux 房主 ↔ macOS 成员，因非交互 macOS CLI 上下文缺少本地网络 TCC 授权，向 RFC1918 局域网出站返回 `EHOSTUNREACH`（errno 65），改经叠加网完成双 TCP 路径反向验证。
- **通过的协议与安全项**：双路 TCP 建链、Match 1 中断开有线路径后第二条 TCP 路径跨过 `proofLifetime` 维持局次不断（0 失能、0 急停）、未分配站位前 Ready 拒收、成员 Return 本机失能隔离、房主 `abortMatch()` 不升级急停、存活单路进入 Match 2 后房主与成员双向 Space 急停（均满足本机先锁存落点后网络扇出、`.relayToMembers`、对端本机直接锁存，且对方复位或下发状态更新均不解锁本机急停，仅本机 `resetLocalEstop()` 解锁）、停机后 0 套接字 0 线程。
- **双机 P7 证据联检**：两轮双端均原子导出 `device.json` / `events.jsonl` / `integrity.json`（`synthetic = false`，0 时钟异常），经 `scripts/room-p7/room_p7.py` 执行 `validate` / `import` / `verify` 均退出 0；`analyze`（场景 `D01`）在两轮均给出 `FAIL = 0`、`safetyFailures = 0`，`integrity.*`、`estop.originOrder`、`estop.relayOrder`、`estop.noRemoteReset` 全 PASS，两端远端锁存均记为 `localDirect`。因缺少 `D3–D6` 四台主机、外部时钟探针锚点与机器人控制包，`analyze` 总体如实判定 `INCONCLUSIVE`（退出码 3）。

尚未验证（明确留待后续阶段）：

- 真实 6 台异构电脑（macOS / Windows / Linux）混合组网与多路无线/物理蓝牙无线电切换；
- 物理 Windows BLE 硬件链路（#552）；
- 实体 roboRIO / SystemCore 台架（含 5C）上的真实使能、Space 全场急停停车时延与断联恢复；
- `MatchRoomBridge` 桌面端正式切换与 UI 联调。
