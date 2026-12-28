# MSRM v2 P2 多路汇聚核心

本文是 ADR-0031 P2 的工程接口。实现只依赖 Foundation，不创建 socket、线程、UI 或机器人控制行为。P1 的 `MatchRoomMultilinkProtocol`、编解码和 `Incident` 急停事件保持不变。

## 1. 链路注册表

`MatchRoomMultilinkPathRegistry` 以 `(memberID, kind, instanceID)` 标识路径：

- `kind`：`ethernet / wifi / bluetooth`，非关键流量按此顺序选路。
- `instanceID`：同类连接代次。`(memberID, kind)` 的高水位在路径摘除后仍保留，旧实例不能复活。
- `state`：`connecting / available / down / protocolConflict`。只有 `available` 能参与选路。

公开入口：

- `register`：来源已关联，直接启用路径。
- `registerConnecting`：登记未关联路径，不影响同类健康旧路径，也不参与选路。
- `markAvailable`：关联完成后启用新路径并切换同类旧实例。旧实例保留 down 快照，队列释放。
- `remove`：摘除一条路径并保留 down 快照，不影响其他类型。
- `markProtocolConflict`：将指定成员的路径标为协议冲突并释放队列。
- `removePeer`：成员生命周期结束时清理路径、代次高水位和待交付事件。
- `availableLinks` / `snapshot`：读取路径、最近收包时刻、状态和队列占用。
- `notePacket`：只更新链路诊断时间，不证明对端新鲜。

`Limits` 必须显式提供 `maxFrames`、`maxBytes`、`maxAge`。关键消息向全部可用链路发送同一份编码；`log` 和 `diagnostic` 只选最高优先级可用路径。队列溢出或队首超时只隔离对应链路，其他成员和链路继续工作。

发送结果是 `MatchRoomMultilinkPath.Outbound`：包含出站 ID、目标链路、编码、关键标记和入队时刻。`complete` 释放容量；`fail` 摘除对应链路；`poll` 交付替换/移除事件并处理队首超时。实际 I/O 由 P3 完成。

`send(_:to:only:at:)` 可用 `only` 限定同一会话的链路子集。未关联路径即使被放入集合也不会发送。非法时间和编码失败返回 `MatchRoomMultilinkPath.Effect.rejected`，合法但没有可用路径返回空数组。

## 2. 会话与状态接口

`MatchRoomMultilinkAggregator` 初始化必须提供房间、本端身份、本端 attachment、时间参数、队列上限和去重窗口。没有生产时间默认值。

- `addPeer`：首次入房握手完成后加入对端，初始化身份与心跳账本。
- `acceptRejoin`：房主显式接纳同 membership 的更高成员 attachment，重置该对端序号与旧新鲜证据。
- `removePeer`：房主显式终结成员生命周期。之后可用同 memberID 和新 membership 调用 `addPeer`；旧 membership 不能复活。
- `updateAuthoritativeState`：房主写入完整、已封装的权威 `State`。低 revision 或同 revision 不同指纹拒绝。
- `confirmedState`：房主当前权威状态，或成员最近采纳的房主状态。
- `localSnapshot`：本机站位、Ready、参赛局次、revision/fingerprint 和 presence。
- `peerSnapshot(for:)`：指定对端自己的站位、Ready、参赛局次、心跳与状态证据。房主的成员视图彼此独立；成员的 `.host` 视图不代表本机。
- `pathSnapshots(for:)` / `availableLinks(for:)`：读取该对端的真实房间路径。
- `makeHeartbeat`：生成带独立序号、当前回显和已确认 revision/fingerprint 的完整消息。
- `receive`：从一条已关联路径接收真实 MSRM v2 字节并返回有序事件。
- `poll`：按注入时钟裁决链路、心跳和状态期限。
- `send(_:to:only:at:)`：向指定成员路由普通或急停帧，可限定待确认会话的链路子集。

`join` 与 `rejoin` 在传输握手边界处理，误送入已关联汇聚器返回 `handshakeBoundary`。P3 先验证来源和请求身份，再调用 `addPeer` 或 `acceptRejoin`。`JoinAccept` 的 envelope attachment 属于房主，body attachment 属于接受成员；成员合法接纳后推进自己的 attachment 并重置本端心跳序号、已发证明与旧回显。

房主生成确认时，`confirmedState` 中目标成员必须未 Ready 且不在参赛名单中。确认只通过 `only` 指定的待确认链路发送；确认后先调用 `replayIncidents`，再恢复普通大厅同步。

## 3. 去重、心跳与命令结果

普通消息使用完整 `(roomID, senderID, membershipID, attachmentID, messageID)` 去重键。首个有效副本立即生效；同键同载荷为重复，同键不同载荷为协议冲突。窗口按 messageID 区间淘汰，不按到达顺序淘汰，窗口内乱序副本不会再次执行。

`recordResult(_:for:)` 将房主的权威响应存入同一有界记录。重复命令只返回 `.duplicate` 和相同响应字节，不再次执行。拒绝响应会核对目标 member/membership/attachment、请求 messageID 和 kind。记录随窗口一起淘汰。

普通报文只更新链路诊断时间。只有 P1 `HeartbeatLedger` 接受的新鲜回显才能刷新 `lastFreshPeerAt`。其他心跳判定统一返回 `heartbeatIgnored`，不返回 `accepted`，也不触发状态处罚。新鲜且一致的 heartbeat 同时确认当前 revision/fingerprint 并刷新 `lastStateAt`。

失联、冲突和超时均闩锁，重复轮询不重复输出本机中止。相同 attachment 的后续状态或心跳不能复活旧局；合法的新 attachment 重连可以恢复大厅同步，但 Ready 仍清空，旧局仍中止。`abort` 的 finished 状态不会保留本机或成员参赛标记。

## 4. 输出事件

| 事件 | 含义 |
| --- | --- |
| `accepted(Message)` | 首个有效普通消息已按规则处理 |
| `heartbeatIgnored(key, verdict)` | 心跳未提供新鲜证明，只保留协议规定的回显或诊断状态 |
| `duplicate(MessageKey)` | 精确副本，不重复执行；有缓存结果时同时返回该结果 |
| `late(MessageKey, reason)` | 旧 attachment、旧 revision 或窗口外消息 |
| `rejected(String)` | 未关联、畸形、越权或来源不符 |
| `emergency(Incident)` | 新的有效急停，交给本机安全适配 |
| `clearReady(MemberID)` | 指定成员的 Ready 必须清除；成员侧本机事件固定为本机 memberID |
| `localDisableAndAbort(MemberID, reason)` | 要求本机失能并中止，memberID 固定为本机 `localMemberID` |
| `peerOffline(MemberID, reason)` | 对端失联诊断 |
| `removePeerFromMatch(MemberID, MatchID)` | 房主将失联成员移出当前局的权威状态请求 |
| `requestSnapshot(MemberID)` | 成员在大厅状态不一致时请求房主完整快照 |
| `linkDown(LinkID, reason)` | 带完整实例代次的结构化链路事件 |
| `enqueue(Outbound)` | 交给 P3 的待发送数据 |

单个成员失联时，房主输出该成员的 `clearReady`、`peerOffline`，必要时输出 `removePeerFromMatch`；其他健康成员继续。只有全部成员都失去有效会话且房主正在参赛时，才输出房主本机 `localDisableAndAbort`。

## 5. 急停历史与转发

急停在普通去重和 revision 之前处理，使用独立 `(roomID, originMemberID, originMembershipID, incidentSequence)`。房主验证来源 member/membership 后先输出本机 `emergency`，再向全部成员路径转发。成员只接受已关联房主链路的事件；第三方成员 membership 由房主入口验证，成员无需掌握其他成员的重连凭证。房主来源事件仍核对房主 membership。

本机通过 `send(.emergency(...))` 发起的事件会进入房间级历史。`replayIncidents(to:at:)` 按 origin/sequence 排序补送，供重连确认后使用。历史覆盖本地发起和已接收事件，房主回送副本不会再次触发本机 `emergency`。

去重历史在房间对象整个生命周期内保留，不通过容量淘汰换取旧事件再次执行的风险；房间对象销毁时随对象释放。本机人工复位不清除它。协议没有远程清除、复位或使能操作。

## 6. 时间与跨会话交接

`Aggregator.Timings` 必填：`heartbeatInterval`、`proofLifetime`、`peerTimeout`、`stateConfirmationTimeout`，全部必须为有限正数并满足证明与失联期限关系。测试使用显式标注的仿真参数。

- 对话 11：消费 `emergency`、`localDisableAndAbort` 和 `clearReady`，映射到本机既有安全流程；不要另定义急停线缆事件。
- 对话 12：使用 `localSnapshot`、`peerSnapshot` 和 `pathSnapshots` 形成 P5 输入。房间路径不能推导机器人连接。
- 对话 13：使用 `matchRoomMultilinkPath*`、`matchRoomMultilinkAggregator*` 和 `matchRoomMultilink*Review` 套件注入链路、去重、心跳、状态、命令和重连故障。

P3 负责 TCP/BLE 适配和实际发送。P4 负责本机安全输出。P5 负责对外 JSON。蓝牙生产启用仍受 ADR-0030 实机门禁限制；真实三路、六机、实体蓝牙与机器人行为不在 P2 验证范围内。
