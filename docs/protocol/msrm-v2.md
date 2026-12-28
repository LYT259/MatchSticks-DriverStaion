# MSRM v2 多路房间协议（P1）

本文是 ADR-0031 的 P1 工程契约。当前交付范围只有 `DSCore` 中的类型、严格编解码、身份生命周期、心跳证明和能力协商。P2 汇聚器已由 PR #577 交付，P3 传输适配已由 PR #596 交付（见 [msrm-v2-transport.md](msrm-v2-transport.md)），P4 与 P2 汇聚器的桥接仍在实施；P5 只读状态契约由 PR #553 交付，P2 权威输入到 P5 视图的只读投影见 [msrm-v2-p5-projection.md](msrm-v2-p5-projection.md)，尚未接入 `MatchRoomBridge` 运行态。

## 1. 外框与版本

v2 保留 v1 的 `MSRM` 魔数、10 字节头、大端整数和 CRC32C。整帧最多 1024 字节，负载最多 1010 字节。版本在 CRC 之前检查，v1 与 v2 不会互相降级解读。

| 偏移 | 字段 | 内容 |
| --- | --- | --- |
| 0..3 | magic | `MSRM` |
| 4 | version | `2` |
| 5 | channel | `0` 成员到房主普通消息；`1` 房主到成员普通消息；`2` 急停事件 |
| 6 | type | 普通消息为 `MessageKind`；急停固定为 `1` |
| 7 | reserved | 必须为 `0` |
| 8..9 | payloadLength | 大端 UInt16 |
| 10.. | payload | 严格消费到末尾 |
| 末尾 4 字节 | CRC32C | 覆盖此前全部字节 |

`MatchRoomMultilinkCodec.version(of:)` 只检查魔数并读取版本，供后续共用 TCP 19795 的入口分派使用；它不解码或采信消息。

## 2. 普通消息信封

普通消息负载的前 56 字节固定为：

| 负载内偏移 | 字段 | 大小 |
| --- | --- | --- |
| 0 | roomID | 8 |
| 8 | senderID | 4 |
| 12 | membershipID | 16 |
| 28 | attachmentID | 8 |
| 36 | messageID | 8 |
| 44 | revision | 8 |
| 52 | stateFingerprint | 4 |
| 56 | body | 按 `MessageKind` 严格解码 |

去重键是 `(roomID, senderID, membershipID, attachmentID, messageID)`。`membershipID` 是非零 128 位值，重连保持不变。`attachmentID` 每次重连递增，普通 `messageID` 只在新 attachment 内从 1 重新递增。序号耗尽返回错误，不回绕。

首次 `join` 尚未分配 memberID，`senderID` 为 0，允许尚未知道 `roomID` 时使用 0。其他已入房消息都要求非零房间和发送者。重连使用原 membership 和新 attachment；确认消息中的目标成员不得已经 Ready 或留在参赛名单中。

## 3. 消息类型与 body

| 值 | `MessageKind` | 方向与 body |
| --- | --- | --- |
| 1 | `join` | 成员 → 房主；`Join` |
| 2 | `rejoin` | 成员 → 房主；`Join` |
| 3 | `joinAccept` | 房主 → 成员；`JoinAccept` |
| 4 | `rejected` | 房主 → 成员；目标 member/membership/attachment + requestMessageID + requestKind + RejectReason |
| 5 | `heartbeat` | 双向；`Heartbeat` |
| 6 | `safetyState` | 成员 → 房主为 3 字节 `SafetyReport`；房主 → 成员为 `State` |
| 7 | `station` | 房主 → 成员；大厅 `State` |
| 8 | `ready` | 成员 → 房主为 Bool；房主 → 成员为大厅 `State` |
| 9 | `countdown` | 房主 → 成员；`State(phase: countdown)` |
| 10 | `matchStart` | 房主 → 成员；`State(phase: auto)` |
| 11 | `phase` | 房主 → 成员；`State(phase: auto/transition/teleop)` |
| 12 | `abort` | 房主 → 成员；`State(phase: finished)` |
| 13 | `snapshot` | 房主 → 成员；完整 `State` |
| 14 | `log` | 双向；剩余字节，非关键 |
| 15 | `diagnostic` | 双向；剩余字节，非关键 |

除 `log` 和 `diagnostic` 外均为关键消息。后续 P2 路由器必须把关键消息并行发往全部可用链路，非关键消息按以太网、Wi-Fi、蓝牙选路。

`Join` body 依次为：6 字节房间码、1 字节名字长度与名字、1 字节能力位、16 字节 membership、8 字节 attachment。`JoinAccept` body 依次为：接受成员号 UInt32、成员 membership、成员 attachment、能力位、完整 `State`。

`Rejection` body 依次为：目标 memberID UInt32、目标 membershipID 16 字节、目标 attachmentID UInt64、requestMessageID UInt64、requestKind UInt8、RejectReason UInt8。成员按这些字段关联权威处理结果，跨 attachment 的同号请求不会混淆。仅 `join` 的 `roomNotFound` 拒绝允许 envelope roomID 为 0，其他已入房拒绝仍要求实际 roomID。

## 4. 权威状态与未分配站位

`State` 编码顺序：

1. `revision` UInt64、`stateFingerprint` UInt32。
2. `matchID` UInt32；0 表示大厅无局次。
3. 站位数量 UInt8，随后每项为 memberID UInt32 + station UInt8。站位 0...5 对应红 1...蓝 3，`0xFF` 表示未分配。
4. Ready 数量 UInt8，随后为升序 memberID 数组。
5. 参赛者数量 UInt8，随后为升序 memberID 数组。
6. `phase` UInt8：`0 countdown`、`1 auto`、`2 transition`、`3 teleop`、`4 finished`、`0xFF` 大厅。

站位、Ready 和参赛者数组都按 memberID 严格升序。站位列表首项必须是房主，站位不得重复。Ready 必须已分配且只存在于大厅，参赛者必须已分配；有局次时房主必须在参赛名单中。`matchID` 与 `phase` 必须同时为大厅标记或同时存在；大厅的参赛者列表必须为空，非大厅的 Ready 列表必须为空。

`stateFingerprint` 是对第 2–6 项规范编码计算的 CRC32C，不包含前面的 revision 和 fingerprint 字段。它用于一致性检错，不是认证。消息的 envelope、心跳和 `State` 内的 revision/fingerprint 必须一致。

公开状态操作：

- `State.initial(memberIDs:revision:)`：所有成员未分配、未 Ready。
- `assigning(_:to:)`：仅大厅；改变或取消站位清除该成员 Ready，并重新计算 revision 与指纹。
- `settingReady(_:for:)`：仅大厅；未分配成员不能 Ready。
- `sealed()` / `calculatedFingerprint()` / `canonicalEncoding()`：生成并核对规范状态；任一数组超过 6 项时返回 `nil`，不做可能溢出的 UInt8 转换。其他语义冲突仍可计算诊断指纹，但 `isValid` 和消息编码会拒绝。

## 5. 心跳序列与回显证明

`Heartbeat` body 固定 44 字节：本方向 attachment UInt64、独立 sequence UInt64、回显 attachment UInt64、回显 sequence UInt64、已确认 revision UInt64、stateFingerprint UInt32。两个回显字段都为 0 表示没有回显；非零时必须成对出现。

`HeartbeatLedger` 只在本地 attachment 内递增心跳序号。初始化和收发都绑定 roomID、本端/对端 memberID 与 membership、direction 和 envelope attachment，并要求双方恰好一端为房主；改房间、改来源、改 membership、改方向或 envelope/body attachment 不一致都不能刷新新鲜度。`makeMessage` 同时生成完整普通信封，`receive` 只接受该对端方向的完整 `Message`。传给 `makeMessage` 的 `messageID` 必须取自本端 `Attachment`，且在当前 attachment 内不复用；复用会构成普通消息同键不同载荷冲突。

收到新序号只更新对端回显依据；只有回显指向本机实际发出的 heartbeat，且注入单调时钟证明其未超过 `proofLifetime`，才刷新 `lastFreshPeerAt`。重复、低序号、旧 attachment、未知回显、过期回显和时间倒退均不刷新。超大序号但没有有效回显会继续抬高序号高水位，后续真实低序号只能判为 stale，这是明文互信模型下的 fail-closed 取舍，不会把旧会话复活。

`beginAttachment(localAttachmentID:peerAttachmentID:)` 要求本端编号严格递增，对端编号可以保持不变或递增；本端序号、已发记录和双方旧新鲜证据随之清理。`resetPeerAttachment` 只推进对端，保留本端序号和已发记录，但清除对端旧新鲜度与回显状态。内部存储不能绕过这些方法直接改写。

`.fresh` 和 `lastFreshPeerAt` 只证明身份匹配的回显新鲜。调用方仍须另比较 heartbeat 的 revision/stateFingerprint 与已采纳权威状态；P2 在状态不一致时必须按 ADR 失能、中止并清 Ready。

`proofLifetime` 没有生产默认值。测试必须显式注入并标注为仿真参数；正式数值等待真实网络测量。

## 6. 独立急停事件

急停不走普通信封，也没有普通 `messageID` 或 revision。channel 为 2、type 为 1，body 固定 36 字节：

| 字段 | 大小 |
| --- | --- |
| roomID | 8 |
| originMemberID | 4 |
| originMembershipID | 16 |
| incidentSequence | 8 |

事件键就是这四个字段。它独立于普通消息去重和 revision，由后续纯协议核心在普通去重之前处理。协议没有远程清除、复位或使能操作；`SafetyReport.emergency == notLatched` 只是对端报告，不产生本机解除动作。

本机锁存、机器人输出和人工复位属于对话 11 的本机安全适配范围，不在 `DSCore` 协议文件中。

## 7. 版本与能力协商

能力位：`multilink = 0x01`、`roomEmergency = 0x02`、`optionalStation = 0x04`，未知位拒绝。发现响应和 RoomMeta 可以携带已知能力子集；入房与 `MatchRoomMultilinkProtocol.negotiate` 选择 v2 时三项必须全部具备。协商只选择提议版本；房间已锁版本时，混用 v1/v2 返回 `versionConflict`，不会尝试另一版本。

发现 v2 保留 `MSRD` 外框与 CRC32C，版本为 2。查询在房间码后增加能力位；应答在端口后依次携带能力位、名字长度和名字。v1 `MatchRoomDiscoveryPacket` 保持原样。

RoomMeta v2 为 `version(2) + flags + nameLength + displayName`。flags 的 bit0 是拓扑，bit1...3 是三项能力，bit4...7 保留且必须为 0。v2 服务 UUID 使用 `msrm-ble-v2:` 与 `msrm-ble-v2-member:` 前缀，与 v1 隔离。现有 `MatchRoomBluetoothMeta` 和蓝牙生产开关不变，ADR-0030 实机门禁仍有效。

## 8. 公开入口

- `MatchRoomMultilinkProtocol`：消息、状态、能力、身份与事件类型。
- `MatchRoomMultilinkCodec`：`encode`、`decode`、`version(of:)`。
- `MatchRoomMultilinkProtocol.Attachment`：membership/attachment/messageID 生命周期。
- `MatchRoomMultilinkProtocol.HeartbeatLedger`：绑定完整身份、可注入时钟的心跳消息生成、回显证明、两端独立 attachment 生命周期和新鲜度读取。
- `MatchRoomMultilinkDiscoveryPacket`：MSRD v2 编解码。
- `MatchRoomMultilinkBluetoothMeta`、`MatchRoomMultilinkBluetoothDiscovery`：BLE v2 元数据与发现派生。

既有 `MatchRoomProtocol`、`MatchRoomFrame`、Host/Client、TCP/Discovery、BluetoothEngine 和 MatchRoomBridge 的 v1 API 不变。

## 9. 金样本与验证

普通 Ready：

```text
4d53524d0200080000390123456789abcdef000000021000000000004000800000000000000200000000000000010000000000000001000000000000000000000000011dd7354f
```

独立急停：

```text
4d53524d0202010000240123456789abcdef00000002100000000000400080000000000000020000000000000001c2732ee8
```

v1 心跳保持：

```text
4d53524d01000d00000c0123456789abcdef0000000280a87c92
```

完整的心跳、发现、RoomMeta 金样本及独立 CRC32C 参考实现位于 `Tests/DSCoreTests/MatchRoomMultilinkV2Tests.swift`。测试还覆盖全消息往返、逐字节截断、逐位翻转、未知枚举、语义冲突、长度越界、随机输入、序号耗尽和 v1/v2 双向拒绝。

```bash
MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
MATCHSTICKS_DRIVER_STAION_TEST_ONLY=matchRoomMultilinkV2 \
swift run DSCoreTests
```

P2/P3 尚未由这些测试实现或验证；v2 权威输入到 PR #553 P5 视图的只读投影见 [msrm-v2-p5-projection.md](msrm-v2-p5-projection.md)（尚未接入 `MatchRoomBridge` 运行态）。真实三路、六机、实体蓝牙和机器人行为也不由纯编解码测试证明。
