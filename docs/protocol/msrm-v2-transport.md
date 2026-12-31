# MSRM v2 P3 传输适配接口

本文说明 ADR-0031 P3 的可复用传输边界。协议与传输实现位于 `DSCore`，P4 端口适配位于 `DSCoreFFI`，不接入产品 UI、正式房间桥接或机器人控制路径。

## 1. 注入式连接

`MatchRoomMultilinkLinkConnection` 是 TCP、蓝牙和内存测试共用的接口：

- `onFrame`：收到一帧完整的 MSRM v2 数据，交给本适配器。
- `onClose`：本连接失效，附诊断原因。
- `write(_:completion:)`：异步报告 `.completed` 或 `.failed(reason)`。
- `close()`：关闭当前连接，不影响其他类型的链路。

`MatchRoomMultilinkHostAdapter` 和 `MatchRoomMultilinkMemberAdapter` 持有 P2 汇聚器。初始化时必须提供显式 `Timings`、`MatchRoomMultilinkPath.Limits`、`dedupWindow`；默认时钟为 `MatchRoomSystemClock`，测试可注入 `MatchRoomClock`。所有仿真时间参数必须标记为仿真，不能视为生产期限。

回调前先设置 `onEffects`，再调用 `attach(_:kind:instanceID:at:)`。`instanceID` 从 1 开始并在本连接生命周期内递增；同类新实例只替换同类旧实例。`onEffects` 在内部状态锁外交付，安全输出先于实际网络写入或关闭动作。不同线程的 effects 和写动作按核心提交顺序串行交付，写动作执行前还会复核连接与令牌，避免 close 后继续 write。

候选路径先发送握手，收到有效确认后才注册为 available 并替换同类旧路径。重连请求使用有界原始握手写；`MatchRoomMultilinkAggregator.receiveRejoinRejection(...)` 只接收与当前待确认请求精确匹配的拒绝，不放开普通未关联流量。已绑定连接只允许同一成员、同一 membership 的精确重复请求，不能通过二次 join 改绑身份。

关联先暂存，确认后提交；失败同时回滚聚合器、端点映射和替换动作。旧同类端点保留到新路径取得有效证明或对端完成清理，避免确认与断链竞态。

## 2. 状态读取与操作

房主适配器提供：

- `confirmedState`、`localSnapshot`、`peerSnapshot(for:)`、`pathSnapshots(for:)`、`timings`、`localDisplayName`。
- `projectionSnapshot()`：在单把内部状态锁内原子采集只读 `MatchRoomMultilinkProjectionSnapshot`（含 `role`、`roomID`、`roomCode`、`localMemberID`、`now`、`timings`、`confirmedState`、`localSnapshot`、全部成员的 `peerSnapshots` 与 `pathSnapshots`、`terminationReason` / `terminated`、`isStopped`、`localDisplayName` 与已提交握手登记的 `memberDisplayNames`）。严格只读、不触发 `poll`、不修改状态，可在 `onEffects` 回调内安全调用。
- `activeConnectionCount`：实际挂接端点数，停止后为 0；成员适配器也有同一接口。`isStopped` 可读取终态门闩。
- `update(_:kind:at:)`：更新房主权威状态，并用指定的状态消息类型广播。
- `sendLog(_:to:at:)`：发送非关键日志，由汇聚器选路。
- `poll(at:)`、`acknowledgeLocalReady()`、`removePeer(_:)`、`stop()`。
- `sendEmergency(_:to:at:)`：本机已锁存后，向指定成员或全部在册成员的全部可用链路发送同一个 `Incident`。
- `containsIncident(_:)`：查询聚合器是否已持有同一事件键。
- `replayIncidents(to:after:at:)`：启动或读取急停重放，按实际写完成自动续批。

成员适配器提供：

- `localMemberID`、`confirmedState`、`localSnapshot`、`pathSnapshots()`、`timings`、`localDisplayName`。
- `projectionSnapshot()`：在单把内部状态锁内原子采集只读 `MatchRoomMultilinkProjectionSnapshot`，捕获 `.host` 的 `peerSnapshots[.host]` 与 `pathSnapshots[.host]`、权威状态、终结状态与本机显示名；初次 `JoinAccept` 到达前 `confirmedState` / `localMemberID` / `roomID` 均为 `nil`。
- `send(_:body:at:)`：创建并发送普通成员消息，例如 `.ready` / `.readyRequest`。
- `sendEmergency(_:at:)`：本机已锁存后，向房主的全部可用链路发送 `Incident`。
- `poll(at:)`、`acknowledgeLocalReady()`、`stop()`。

省略急停接口的 `at` 时使用适配器自己的时钟。Ready 和比赛资格仍由上层本机会话裁决。适配器只把成员 Ready 请求交给房主权威处理；它不提供远程使能、远程解除急停或机器人连接接口。P5 投影可直接调用 `RoomV2StateProjector.project(hostAdapter:...)` 或 `RoomV2StateProjector.project(memberAdapter:...)` 消费原子快照（见 [msrm-v2-p5-projection.md](msrm-v2-p5-projection.md)）；桌面端 `MatchRoomBridge` 仍走 v1，未切到生产 v2。

```swift
member.onEffects = { effects in
    for effect in effects {
        switch effect {
        case .emergency(let incident):
            break // 对话 11：消费 P1 Incident，不另定义急停事件。
        case .localDisableAndAbort(let memberID, let reason):
            break // 对话 11：转交本机安全适配。
        case .clearReady(let memberID):
            break // 清除对应成员的本机 Ready。
        default:
            break
        }
    }
}

let local = member.localSnapshot
let links = member.pathSnapshots()
let hostState = host.peerSnapshot(for: memberID)
```

## 3. 握手、历史与急停重放

`MatchRoomMultilinkAggregator.acceptInitialJoin(...)` 处理首次确认，`acceptRejoin(...)` 保持 P2 的重连入口。两者都使用统一出站 messageID 和成员/attachment 作用域，不能用手工消息替代。

- 首次 `join` 在注册链路前验证，再分配 memberID、更新权威状态并注册路径。
- 重连使用 `preparePeerRejoin` → 新实例 `registerLink` → `acceptRejoin`。成员的 `prepareRejoin` 先清 Ready 和中止旧局。
- 初次确认可经 `join` 在同一 attachment 的后续路径重放；后续路径收到已知确认只按副本去重，不重复执行入房。
- 每名成员只保留当前 attachment 的确认历史。其他成员的重连不能挤掉它；旧 attachment、异载荷、错误成员和错误目标仍被拒绝。envelope attachment 属于发送方，body attachment 属于接受成员。
- `removePeer` 先计算并验证新名单，再提交 peer、端点和握手历史变更；失败不留下半提交状态。

重放游标、完成计数和重置状态由房主适配器统一持有。最后一批实际写完后，房主发送当前权威快照。所有权威状态发送共用同一门控，第三方 Ready、入房和重连不能提前解除该门控。成员收到该快照前只能发握手、心跳和急停，普通发送及 Ready 请求返回 `incidentReplayPending`。完成快照必须晚于本轮 JoinAccept 的 attachment/messageID，重连前延迟到达的旧快照不能解除门控。重放读取是幂等的，完成查询不会从头重发；新历史或失败导致的重置会启动新批次。

## 4. P4 急停端口

`MatchRoomMultilinkSafetyPort` 在 `DSCoreFFI` 实现 `MatchRoomEmergencyTransportPort`，分别通过 `init(host:)` 和 `init(member:)` 创建。它只搬运 P1 `Incident`，不执行本机锁存、失能或复位。

聚合器是线缆扇出与重放的唯一权威。P4 对已持有事件的 `.relayToMembers` 不再次广播；本机房主新事件经 `sendEmergency` 入历史并发送，正常实时事件不会触发全历史重放或额外快照。`.replayToMember` 共用同一重放驱动，成员 `.sendToHost` 仍严格校验本机 origin。

```swift
let port = MatchRoomMultilinkSafetyPort(host: host)
let safety = MatchRoomSafetyAdapter(sink: localSink, transportPort: port,
                                    dispatchMode: .synchronousAfterLocalSafety)
// onEffects 中的 emergency 先交给 safety.receiveMSRMv2EmergencyIncident。
// 本机安全输出完成后，P4 再把出站意图交给 port。
```

## 5. TCP 与版本入口

`MatchRoomEntryFrameStream` 按首帧选择 `.v1` 或 `.v2`，随后锁定该连接版本。`MatchRoomVersionedHostTransport` 在同一监听入口分派两种协议，原 `MatchRoomHostTransport` 继续处理 v1，默认独立启动方式不变。共享监听只由入口统一回收；独立 `legacy.stop()` 只关闭 v1 房间，不关闭 v2 监听。已经独立运行的 legacy 会被共享入口拒绝，不能形成两个监听。

v2 必须显式提供 `pathClassifier`。它接收 `MatchRoomTCPLocalInterface`（实际本地地址、接口名称与索引），返回以太网或 Wi-Fi；缺少映射时入口拒绝启动 v2，返回蓝牙也会拒绝。接口类型来自系统绑定信息和调用方配置，不用连接顺序猜测物理介质。测试中的类型映射属于仿真配置。

`MatchRoomTCPMultilinkConnection.connect(...)` 支持独立 `MatchRoomTransportBinding`。调用方把该连接的绑定与 `attach` 的 `kind` 对应起来。每个连接都有独立读写线程和发送完成回调。`onTerminate` 由连接锁保护；终止后注册会立即补偿通知。

```swift
let server = MatchRoomVersionedHostTransport(
    binding: .loopback, port: 0, legacy: legacyHost, multilink: multilinkHost,
    pathClassifier: { interface in .ethernet }) // 回环仿真映射
let endpoint = try server.start()
let connection = try MatchRoomTCPMultilinkConnection.connect(endpoint: endpoint, binding: .loopback)
member.attach(connection, kind: .ethernet, instanceID: 1, at: clock.now())
connection.start()
```

## 6. 蓝牙原型与门禁

`MatchRoomBluetoothMultilinkConnection` 复用 `MatchRoomBluetoothDriver` 和 BT-SAR。原重组器默认仍只接受 v1；v2 必须显式指定 `expectedVersion: 2`。

只有 `gate: .simulationOnly` 或显式 `gate: .experimentalBridgeOptIn` 才能创建连接；默认门控严格保持 `.productionDisabled`，返回 `MatchRoomMultilinkBluetoothError.productionGateClosed`，生产路径不会隐式启用蓝牙。平台驱动通过 `driverDidConnectLink`、`driverDidReceiveFragment`、`driverDidBecomeReadyToWrite`、`driverDidDisconnectLink`、`driverDidChangeAdapterState` 和 `step` 注入实际事件。

实验性桥接层 `MatchRoomMultilinkBLEBridge`（`Sources/DSCore/MatchRoomMultilinkBLEBridge.swift`）只接受显式 `gate: .experimentalBridgeOptIn`，对接 `DSCoreBluetoothProtoFFI`（`mds_ble_proto_ffi.h`）与 `crates/mds-ble` 契约：

- 通过 `MatchRoomMultilinkBLELinkDriver` / `MatchRoomMultilinkBLEFFIVTableDriver` 统一映射适配器状态（`poweredOn` / `poweredOff` / `unauthorized` / `unsupported`）、分片写结果（`accepted` / `backpressured` / `unavailable`）与 `20...512B` MTU 钳制（覆盖 `20B` / `23B` / `185B` 小 MTU）。
- 每对端独立维护 BT-SAR（强制 MSRM v2）与有界优先级出站队列：急停事件抢占队首并受专用保留字节保护，批量帧在反压下可丢弃，慢对端卡滞超时仅摘除该对端而不阻塞健康对端。
- 适配器断电、撤权、不支持或对端断链时仅将 BLE 路径标为 `.down` 并清空半帧与队列，绝不伪造急停事件，也不阻塞健康以太网 / Wi-Fi 路径；恢复 `.poweredOn` 后按新代次重新建链。
- 该桥接层属于软件原型契约，不构成物理 Windows 蓝牙（#552）、实体射频或真机安全已验证的证据。

允许先 `attach` 再 `open()`；连接会暂存一条握手直到 `driverDidConnectLink`，超过 `handshakeTimeout` 会以 `handshakeTimedOut` 完成失败并关闭。底层已建链时可先 `open()` 再 `attach`。`isConnected` 可读取就绪状态。`open()` 由调用方触发，后续建立和超时由调用方或 `bus.stepAll()` / `poll` 驱动。

驱动的 MTU 与分片写调用都在连接锁外。写令牌记录 ready 代次，避免 ready 先于 backpressured 返回时丢唤醒；溢出写恰好完成一次失败回调。仿真总线按连接 UUID 隔离同 peer 的新旧实例，旧实例关闭不会拆掉替换后的通道。`simulationChannel` 是公开的仿真标识；`MatchRoomBluetoothSimulatedDriver.openLink(multilink:to:targetChannel:)` 和 `writeFragment(multilink:_:to:)` 支持定向注入，旧原始重载只保留单实例兼容。默认队列和超时沿用 ADR-0030 原型暂定护栏，不是实测核定的生产期限。

BLE 反压和单路丢失只影响蓝牙路径，是否中止会话由剩余链路、心跳和权威状态共同决定。实机蓝牙、六机并发和 50 Hz 共存仍受 ADR-0030 实机门禁限制。

## 7. 停止与资源

`stop()` 是终态门闩：停止后更新、发送、轮询和新连接挂载均被拒绝，新连接立即关闭。推荐停止顺序：先 `member.stop()` / `host.stop()`，再对 TCP 连接调用 `stopAndWait()`，最后 `server.stop()`。`start()` 与 `stop()` 共用 handoff 锁，停止中的启动不能创建新监听；已停止的适配器不能再次启动。

TCP 挂载与服务器停止由 handoff 锁串行化。资源统计保留已摘牌但未释放的 socket 和未退出线程，历史连接不通过强引用滞留。`resources.isIdle` 只在它们都释放后成立。`MatchRoomHostTransport.connectionResources` 排除监听，供共享入口汇总；独立 `resources` 的既有口径不变。

## 8. 验证边界

自动化验证包括版本隔离、真实回环 TCP、多路选路、重连回滚、候选确认、写失败、旧实例回调、六节点内存仿真、P4 真实端口、多批急停重放、停止门闩、BLE 实例替换与超时，以及 v1 既有传输回归。

这些结果不证明真实物理三路、六台实体电脑、蓝牙射频、机器人行为或生产时间参数。正式认证与加密仍另立 ADR。
