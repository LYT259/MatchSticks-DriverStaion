# MSRM v2 P2 多路汇聚核心

本文是 ADR-0031 P2 的工程接口。实现只依赖 Foundation，不创建 socket、线程、UI 或机器人控制行为。P1 的 `MatchRoomMultilinkProtocol`、编解码和 `Incident` 急停事件保持不变。

## 1. 链路注册表

`MatchRoomMultilinkPathRegistry` 以 `(memberID, kind, instanceID)` 标识路径：

- `kind`：`ethernet / wifi / bluetooth`，非关键流量按此顺序选路。
- `instanceID`：同类连接代次。高水位在路径摘除和 `removePeer` 后仍保留，旧 socket 的迟到回调不能指向新 membership 的链路。
- `state`：`connecting / available / down / protocolConflict`。只有 `available` 能参与选路。

`registerConnecting` 不影响同类健康旧路径。`markAvailable` 或 `register` 完成关联后才切换同类实例，旧实例保留 down 快照并释放队列。`remove` 只摘除指定实例；`markProtocolConflict` 隔离指定成员的现有路径；`removePeer` 清理路径与待交付事件，但不重置代次。

`availableLinks` / `snapshot` 读取路径、状态和队列占用。`lastPacketAt` 初始为 nil，只由通过房间、来源和 attachment 校验的帧更新，down/protocolConflict 不再更新。它只用于诊断，不证明对端在线。

`Limits` 必须显式提供 `maxFrames`、`maxBytes`、`maxAge`。关键消息向全部可用链路发送同一份编码；`log` 和 `diagnostic` 只选最高优先级可用路径。队列溢出或队首超时只隔离对应链路，其他成员和链路继续工作。

`send(_:to:only:at:)` 可用 `only` 限定链路子集。非法时间和编码失败返回 `MatchRoomMultilinkPath.Effect.rejected`，合法但没有可用路径返回空数组。所有生命周期事件按 `(kind, memberID, instanceID)` 全序交付。

## 2. 出站身份与作用域

`MatchRoomMultilinkAggregator` 内部持有 P1 `Attachment`，统一分配本端普通消息、心跳、状态、入房确认和命令结果的 messageID。

- `makeMessage(_:body:)`：创建普通消息。
- `makeStateMessage(_:)`：用当前 `confirmedState` 创建房主状态消息。
- `makeHeartbeat(to:at:)`：创建带独立心跳序号和当前回显的消息。
- `nextOutgoingMessageID`：读取下一 ID 供特殊 body 使用；heartbeat 和 JoinAccept 仍必须走专用工厂。
- `makeHeartbeat(messageID:to:at:)`：保留的显式 ID 入口，只接受 `nextOutgoingMessageID`。
- `recordResult(_:for:)`：返回实际分配好 ID 的权威响应；重复命令重放同一响应字节。

每个出站键还登记作用域：普通状态可重发同一帧；heartbeat 绑定唯一成员；JoinAccept 绑定成员和 attachment；命令结果绑定原请求成员。跨成员心跳误投返回 `heartbeatTarget`，手工 heartbeat/JoinAccept 返回 `messageFactoryRequired`。成员本端会话失效或 pending 时不消耗新 ID；房主的目标无关工厂可在后续发送时被具体目标拒绝。

发送核对完整身份、规范编码与已分配键。旧键只有载荷完全相同且作用域允许时才可重发；同键不同载荷在本机就被拒绝。工厂与发送共用有界出站记录，新 attachment 从 messageID 1 重新分配。

`completeOutbound(_:at:)` 在真实写出后释放容量；`failOutbound(_:at:reason:)` 将失败链路置为 down 并返回结构化事件。

## 3. 会话与重连

- `addPeer`：首次入房握手完成后加入对端，拒绝继承旧 Ready/参赛身份。
- `prepareRejoin(attachmentID:)`：成员登记更高待确认 attachment，本机立即清 Ready 和中止旧局。
- `makeRejoin(roomCode:displayName:)`：创建该 attachment 的请求。
- `registerLink`：准备后只接受各类型更高 instance，并加入待确认链路集合。
- `cancelRejoin()`：取消 pending 请求；不恢复 Ready 或旧局，后续只能使用更高 attachment。
- `preparePeerRejoin(memberID:membershipID:attachmentID:links:at:)`：房主先登记已验证请求及期望的新链路，再调用 `registerLink` 注册这些链路。低 attachment 不能覆盖更高 pending。
- `acceptRejoin(memberID:membershipID:attachmentID:only:at:)`：房主核对请求、期望链路和实际 available 状态后发送真实确认。`only` 可以是待确认集合的非空子集，部分健康链路即可完成。
- `removePeer`：显式终结成员生命周期，之后可用同 memberID 和新 membership 重新 `addPeer`。

成员只有在 `prepareRejoin` 登记的新链路上发送请求和接受确认，旧实例重注册不会进入待确认集合。`JoinAccept` 必须匹配待确认 attachment，且 revision 不得回退。被拒绝的旧链路或过早副本不进入去重表，后续合法副本仍能执行。

房主的 `confirmedState` 中目标成员必须未 Ready 且不在参赛名单中，否则返回 `joinAcceptState`。只有确认帧实际进入至少一条登记的待确认链路后，才推进对端 attachment、重置旧回显并恢复 online。之后先分批补送急停，再恢复普通大厅同步。

envelope attachment 属于房主，body attachment 属于接受成员；新发送方 attachment 的去重窗口从 messageID 1 开始。初始确认若推进房主 attachment，也同步心跳账本。重连快照按完整权威状态恢复，revision 和规范编码必须一致，旧 matchID/phase 回退仍拒绝；断线期间的更高局次不会被误用增量门禁。

误送入已关联汇聚器的 `join` / `rejoin` 返回 `handshakeBoundary`，由 P3 在握手边界处理。匹配请求的权威 `Rejection` 会清理 pending；取消或拒绝都不恢复旧局。

## 4. 权威状态与 Ready 证据

- `updateAuthoritativeState`：房主写入完整、已封装的权威 `State`。拒绝低 revision、同 revision 不同规范编码、旧 matchID、phase 倒退、局次重叠及赛中新增 participants。
- `confirmedState`：房主当前权威状态，或成员最近采纳的房主状态。
- `localSnapshot`：本机站位、Ready、参赛局次、revision/fingerprint 和 presence。
- `peerSnapshot(for:)`：指定对端自己的站位、Ready 和参赛局次。其 `revision/stateFingerprint` 是对端最近确认值，不是房主本地刚写入的值。
- `pathSnapshots(for:)` / `availableLinks(for:)`：读取真实房间路径。

房主的本地状态写入不刷新成员的 `lastStateAt`。`stateConfirmationTimeout` 针对对端确认计时，且必须大于 `heartbeatInterval`。普通 State 更新状态内容与状态时间，但不把 unknown/offline 改为 online；只有有效握手或新鲜且一致的心跳能恢复 online。非新鲜心跳统一返回 `heartbeatIgnored`，不刷新、不处罚。

普通房主中止、finished 或被移出参赛都会产生本机失能中止与清 Ready。回大厅会解除 `hostAborted` 原因，但保留本机重新 Ready 闩锁。只有已分配且在线的本机调用 `acknowledgeLocalReady()` 后，才允许 Ready 或进入新局。大厅 mismatch、迟到快照和恢复心跳都不能代替这一步。

matchID 在房间内单调不复用，phase 只能前进，同局 participants 只减不增。开赛时冻结 Ready 参赛名单的资格检查由上层房主会话层负责；P2 验证完整快照的顺序与一致性，不把观战者或迟入成员强行纳入比赛。

## 5. 冲突终结

同键不同载荷或无法一致的权威状态属于协议冲突。冲突路径进入 protocolConflict，普通发送被拒绝。房主在本机失能中止的同时推进权威 finished，向健康成员发送 abort 和绑定成员身份的 `Rejection.inconsistentState`，然后设置 `terminatedReason` 并输出 `roomTerminated` 事件，终结房间对象。

终态 `Rejection` 必须同时满足 `requestKind == .abort` 和 `reason == .inconsistentState`。`.abort` 不是成员可发出的请求类型，因此普通 Ready 等命令的同名拒绝只终止该请求，不终结房间。终态拒绝也遵守普通 attachment、身份和 messageID 窗口规则。其 `requestMessageID` 指向本次终态 stateMessage，仅用于关联诊断，不作为成员请求关联。

成员直接检测到冲突时也终结；收到来源、membership 和 attachment 均匹配的上述终态拒绝后，输出本机失能、清 Ready 和 `roomTerminated`，随后同样终止。该拒绝是退役证据，不是远程复位或控制命令。

终止后拒绝心跳、普通接收、状态写入、入房、重连和后续 Ready。`confirmedState`、`terminatedReason`、末次状态时间与 protocolConflict 快照仍可读取，但不允许半恢复。`confirmedState` 是本机终止前最后采纳的状态，终止原因以 `terminatedReason` 为准。需要继续练习时必须创建新 roomID 和新房间对象。

终态 abort、snapshot 和 Rejection 的指定 outbound 保留，其他旧业务队列清空。保留项在完成最后一条后才发出 linkDown；`failOutbound` 或队首超时则立即清理并置为 down。成员本地终止直接清空普通 outbox。`completeOutbound` 仅在 registry 实际出队时生效；终止不通过提前发出 linkDown 或误保留普通业务帧实现。

## 6. 去重与命令结果

普通消息使用完整 `(roomID, senderID, membershipID, attachmentID, messageID)` 去重键。首个有效副本立即生效；同键同载荷为重复，同键不同载荷为冲突。窗口按 messageID 区间淘汰，窗口内乱序副本不会再次执行。

`recordResult` 将权威响应存入同一有界记录。重复命令只返回 `.duplicate` 和相同响应字节，不再次执行。拒绝响应核对目标 member/membership/attachment、请求 messageID 和 kind。不可编码结果不会进入缓存，记录随窗口一起淘汰。

失联和超时均闩锁，重复轮询不重复输出本机中止。相同 attachment 的后续状态或心跳不能复活旧局。重连后保持未 Ready，之后由本机显式 `acknowledgeLocalReady` 才可重新 Ready。

## 7. 输出事件

| 事件 | 含义 |
| --- | --- |
| `accepted(Message)` | 首个有效普通消息已处理 |
| `heartbeatIgnored(key, verdict)` | 未提供新鲜证明的心跳 |
| `duplicate(MessageKey)` | 精确副本，不重复执行；有缓存结果时同时返回该结果 |
| `late(MessageKey, reason)` | 旧 attachment、revision、matchID 或窗口外消息 |
| `rejected(String)` | 未关联、畸形、越权、错配、来源不符或房间已终止 |
| `emergency(Incident)` | 新的有效急停，交给本机安全适配 |
| `clearReady(MemberID)` | 清指定成员 Ready；成员侧本机事件固定为本机 memberID |
| `localDisableAndAbort(MemberID, reason)` | 本机失能中止，memberID 固定为 `localMemberID` |
| `peerOffline(MemberID, reason)` | 对端失联诊断 |
| `roomTerminated(reason)` | 协议冲突导致本房间对象终结，驱动退役 |
| `removePeerFromMatch(MemberID, MatchID)` | 房主将失联成员移出当前局的权威状态请求 |
| `requestSnapshot(MemberID)` | 成员在大厅状态不一致时请求房主完整快照 |
| `linkDown(LinkID, reason)` | 带完整实例代次的结构化链路事件 |
| `enqueue(Outbound)` | 交给 P3 的待发送数据 |

单个成员失联时，房主输出该成员的 `clearReady`、`peerOffline`，必要时输出 `removePeerFromMatch`；其他健康成员继续。只有全部成员都失去有效会话且房主正在参赛时，才输出房主本机 `localDisableAndAbort`。协议冲突另有上述全房间失能和终结语义。

## 8. 急停历史与补送完成

急停在普通去重和 revision 之前处理，使用独立 `(roomID, originMemberID, originMembershipID, incidentSequence)`。房主验证来源 member/membership 后先输出本机 `emergency`，再向全部成员路径转发。重复副本不重复执行，也不再次向全员扇出。成员只接受已关联房主链路的事件；第三方 membership 由房主入口验证，成员无需掌握其他成员的重连凭证。房主来源事件仍核对房主 membership。

本机通过 `send(.emergency(...))` 发起的事件先校验 `isWellFormed`，再进入房间级历史。`incidentReplayBatch(to:after:at:)` 按 origin/sequence/membership 全序分批补送。只有全部目标链路都有容量时才入队下一事件；游标未前进的事件不会因队列溢出被丢弃或打断全部链路。

批次结果包含：

- `cursor`：最后成功入队的事件。
- `remaining`：尚未入队的事件数。
- `pendingOutboundCount`：已入队但尚未完成写出的数量。
- `requiresRestart`：游标失效，必须重同步。
- `isComplete`：`remaining == 0`、`pendingOutboundCount == 0` 且无需重同步。

调用方用 `completeOutbound` 释放容量并从 `cursor` 取下一批，同时用 `poll` 处理慢链路。任一关联 outbound 失败、链路摘除、直接 queueOverflow 或队列停滞都会使旧游标失效；继续使用非 nil 游标返回 `incidentReplayRestart`。新历史插入也会让旧游标失效。随后从 nil 调用，重新读取完整历史，直到全部写出完成。非法时间或不存在的 outbound 不会扣减 pending。

历史覆盖本地发起和已接收事件，房主回送副本不会再次触发本机 `emergency`。去重历史在房间对象整个生命周期内保留，房间对象销毁时释放；本机人工复位不清除它。协议没有远程清除、复位或使能操作。

## 9. 时间与跨会话交接

`Aggregator.Timings` 必填：`heartbeatInterval`、`proofLifetime`、`peerTimeout`、`stateConfirmationTimeout`，全部必须为有限正数并满足期限关系。测试使用显式标注的仿真参数。

- 对话 11：消费 `emergency`、`localDisableAndAbort` 和 `clearReady`，映射到本机既有安全流程；不要另定义急停线缆事件。`terminatedReason` 用于驱动房间对象退役。
- 对话 12：使用 `localSnapshot`、`peerSnapshot` 和 `pathSnapshots` 形成 P5 输入。`protocolConflict` 在 P5 的三值 `presence.state` 中映射为 `unknown`，另用诊断原因保留冲突详情。房间路径不能推导机器人连接。
- 对话 13：使用 `matchRoomMultilinkPath*`、`matchRoomMultilinkAggregator*` 和 `matchRoomMultilink*Review` 套件注入链路、去重、心跳、状态、命令和重连故障。

P3 负责 TCP/BLE 适配和实际发送。P4 负责本机安全输出。P5 负责对外 JSON。蓝牙生产启用仍受 ADR-0030 实机门禁限制；真实三路、六机、实体蓝牙与机器人行为不在 P2 验证范围内。
