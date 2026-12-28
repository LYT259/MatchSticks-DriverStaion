# MSRM v2 P2 多路汇聚核心

本文是 ADR-0031 P2 的工程接口。实现只依赖 Foundation，不创建 socket、线程或机器人控制行为。P1 的 `MatchRoomMultilinkProtocol`、编解码和急停事件类型保持不变。

## 1. 链路注册表

`MatchRoomMultilinkPathRegistry` 以 `(memberID, kind, instanceID)` 标识路径：

- `kind`：`ethernet / wifi / bluetooth`，非关键流量按此顺序选路。
- `instanceID`：同类连接代次。新实例只替换同类旧实例，旧连接不能覆盖新连接。
- `state`：`connecting / available / down / protocolConflict`。只有 `available` 能参与选路。

公开入口：

- `register`：关联并启用路径；更新同类实例。
- `registerConnecting`：登记未关联路径，不参与选路。
- `markAvailable`：完成来源关联后启用。
- `remove`：摘除一条路径，不影响其他类型。
- `availableLinks` / `snapshot`：读取路径、最近收包时刻、队列帧数和字节数。
- `notePacket`：只更新链路诊断时间，不证明对端新鲜。

`Limits` 必须显式提供 `maxFrames`、`maxBytes`、`maxAge`。关键消息向全部可用链路发送同一份编码；`log` 和 `diagnostic` 只选最高优先级可用路径。队列溢出或队首超时只摘除对应链路，其他成员和链路继续工作。

发送结果是 `MatchRoomMultilinkPath.Outbound`：包含出站 ID、目标链路、编码、关键标记和入队时刻。`complete` 释放容量；`fail` 摘除对应链路；`poll` 处理队首超时。实际 I/O 由 P3 完成。

## 2. 接收汇聚器

`MatchRoomMultilinkAggregator` 管理成员会话、去重、心跳、权威状态和急停。初始化必须提供房间、本端身份、本端 attachment、时间参数、队列上限和去重窗口。

- `addPeer`：加入一个房主/成员对端，初始化身份和心跳账本。
- `registerMembership`：登记急停发起端 membership 证据。
- `registerLink` / `removeLink`：注册或移除该对端的路径。
- `receive`：从一条已关联路径接收真实 MSRM v2 字节并返回有序事件。
- `makeHeartbeat`：生成带独立序号和当前回显的完整心跳消息。
- `send`：向指定成员路由普通或急停帧。
- `peerSnapshot` / `poll`：读取权威状态并裁决超时。

普通消息使用完整 `(roomID, senderID, membershipID, attachmentID, messageID)` 去重键。首个有效副本立即生效；同键同载荷为重复，同键不同载荷为冲突。窗口内乱序可接受，窗口外旧消息只记为 late。高 messageID 不能让低 revision 状态覆盖新状态。

## 3. 输出事件

| 事件 | 含义 |
| --- | --- |
| `accepted(Message)` | 首个有效普通消息已按规则处理 |
| `duplicate(MessageKey)` | 精确副本，不重复执行 |
| `late(MessageKey, reason)` | 旧 attachment、旧 revision 或窗口外消息 |
| `rejected(String)` | 未关联、畸形或来源不符 |
| `emergency(Incident)` | 新的有效急停，交给本机安全适配 |
| `clearReady(MemberID)` | 权威状态要求清 Ready |
| `localDisableAndAbort(MemberID, reason)` | 要求本机失能并中止当前局 |
| `peerOffline(MemberID, reason)` | 对端失联诊断 |
| `enqueue(Outbound)` | 交给 P3 的待发送数据 |

急停先在普通去重和 revision 之前验证，使用独立 `(roomID, originMemberID, originMembershipID, incidentSequence)`。房主收到有效成员事件后，本机 `emergency` 事件排在任何转发 `enqueue` 之前；重复事件不重复执行。没有远程清除、复位或使能操作。

普通报文只更新链路诊断时间。只有 P1 `HeartbeatLedger` 接受的新鲜回显才能刷新 `lastFreshPeerAt`。revision 和 `stateFingerprint` 必须继续与权威状态一致；不一致时按状态机清 Ready 或失能中止。

## 4. 时间与重连

`Aggregator.Timings` 必填：`heartbeatInterval`、`proofLifetime`、`peerTimeout`、`stateConfirmationTimeout`。没有生产默认值。测试必须注明所用值是仿真参数。

失联分别输出：

- 全部路径丢失：`allLinksLost`。
- 新鲜心跳超期：`heartbeatExpired`。
- 权威状态确认超期：`stateUnconfirmed`。
- 同键冲突或权威状态不一致：`messageConflict` / `inconsistentState`。

重连保留 membership 和权威站位，attachment 递增，Ready 清空，本机旧局不恢复。旧 attachment 的 Ready、开赛和心跳不能复活会话。清 Ready 与旧局失能中止通过事件交给上层，不由协议层直接控制机器人。

## 5. 会话交接

- 对话 11：消费 `emergency(Incident)`、`localDisableAndAbort` 和 `clearReady`，映射到本机既有安全流程；不要另定义急停线缆事件。
- 对话 12：使用 `MatchRoomMultilinkPeerSnapshot` 和 `MatchRoomMultilinkPath.Snapshot` 形成 P5 输入。`presence` 区分 online/offline/unknown/protocolConflict；不得从房间路径推导机器人状态。
- 对话 13：使用 `matchRoomMultilinkPathRegistry`、`matchRoomMultilinkRouter`、`matchRoomMultilinkFlowControl`、`matchRoomMultilinkByteBudget`，以及 `matchRoomMultilinkAggregator*` 套件注入重复、乱序、过期、冲突、超时和重连。

P3 负责 TCP/BLE 适配和实际发送。P4 负责本机安全输出。P5 负责对外 JSON。真实三路、六机、实体蓝牙与机器人行为不在 P2 的验证范围内。
