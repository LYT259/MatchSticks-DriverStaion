# ADR-0024：联机练习房间接入 Tauri 桌面宿主——控制链、安全门硬绑定与桥接契约

- 状态：已接受（Accepted）
- 日期：2026-12-08
- 关系：把 [ADR-0017](0017-multiplayer-room-protocol-and-host-authority.md) 的房间核心与 [ADR-0020](0020-multiplayer-room-transport-and-discovery.md) 的传输层、局域网发现，经 `Sources/DSCoreFFI` 接进 Tauri 2 壳（ADR-0010、[ADR-0021](0021-tauri-shell-safety-parity.md)）。安全门、运行态配置锁与停机入口全部沿用 ADR-0021 的后端裁决，不新增任何使能路径，不放宽任何门禁；回环探针豁免仍是 [ADR-0016](0016-auto-sim-loopback-and-probe-session.md) 的那一条。
- 范围约束：只改 `Sources/DSCoreFFI/` 与 `app/src-tauri/src/`、`app/src-tauri/tests/room_bridge.rs`、`Tests/DSCoreTests/MatchRoomBridgeTests.swift`。不改 `app/web/` 与旧版 macOS SwiftUI 壳，不改 `lifecycle.rs` / `stop_keys.rs`。房间引擎整体不动；唯一例外是房主踢人（PR #198，Issue #197）补了 `MatchRoomHost.removeMember` 与传输层的 `.memberRemoved` 排空通道（`Sources/DSCore/MatchRoomHost.swift`、`MatchRoomTransport.swift`），协议 v1 报文格式不变。真实联机界面（第 4 步）全部留给 Antigravity，本条是给它的交接契约。
- 编号核查：新建前核对 `origin/beta` 与全部远端分支、本机并行工作树的 `docs/decisions/`，最新为 `0022`，`0023` / `0024` 未被占用；按任务指定取 `0024`。

## 背景

联机练习房间的协议、权威核心、传输层与发现都已在 `DSCore` 里，但没有一条路把它们接到桌面上：Tauri 壳没有任何房间命令，界面拿不到房间状态。房间协议本身只同步时间表与协作状态，协议里没有使能——「让一台 Driver Station 的机器人动起来」永远只能是本机操作员的决定。

所以这一步要做的不是「加一组网络命令」，而是回答：房间的消息到了本机之后，凭什么让本机使能，什么时候必须失能，以及本机停机与房间网络谁先。

## 决策

### 1. 三层各管一件事

| 层 | 位置 | 只负责 |
| --- | --- | --- |
| Rust 命令层 | `app/src-tauri/src/room.rs` | 把前端参数整理成 JSON、调一次 `ds_core_room_call`、把结果原样交回。没有、也不许有任何使能相关入口 |
| 房间桥接层 | `Sources/DSCoreFFI/MatchRoomBridge.swift` | 持有房间传输与发现、执行房间命令、把房间输出交给 `CoreBridge`、渲染房间状态 |
| 本机裁决 | `Sources/DSCoreFFI/CoreBridge.swift` 的 `room*Locked` 方法 | Ready 过不过门禁、到点起不起跑、什么时候失能、运行态锁何时生效 |

C ABI 只新增一个入口：`char *ds_core_room_call(ds_core *core, const char *operation, const char *arguments_json)`。它是追加，不是破坏性变更：`ds_core_version` 仍是 `0.2.0-ffi.0`。`core` 为空时返回 `NULL`，其余情况一律返回 JSON。`arguments_json` 必须是 JSON 对象——数组、`null`、标量一律回 `invalidArgument`，无参命令也一样。

### 2. 安全门硬绑定：房间只能「请求」，使能永远由本机裁决

**Ready**（`room_set_ready {ready: true}`）与**同步开赛**共用同一张真值表，顺序与 `SafetyGate.evaluateEnable` 相同：

1. 房间前置状态：不在房间里（`notInRoom`）、房主失联（`hostLost`）、房间不在大厅（`notInLobby`）、房间里的比赛武装或进行中（`roomMatchActive`）。
2. 机器人已使能（`enabled`）、单机 Practice 进行中（`practiceActive`）。
3. 远端急停回传（`remoteEstop`）→ 本地急停锁存（`estopLatched`）→ 未连接（`notConnected`）→ UI 心跳看门狗（`watchdogUnhealthy`）→ 全局停机监听未就绪（`globalStopUnavailable`）。配置变更在途时是 `configChanging`。
4. 全局停机门禁的唯一豁免仍是 ADR-0016 的回环探针会话（手动 IP 与已连接对端都是回环地址，且壳层显式开了探针会话）。豁免中途失效（对端换成非回环）同样失能并中止。

不满足时后端拒绝并给出原因码，命令当场返回 `{ok: false, code}`；同一原因码同时写在 `room.ready.refusal` 上，按钮的禁用态与提示文字读它。

**Ready 只是一份有期限的同意**。它从操作员按下起，到起跑那一刻止：

- 统一开赛时刻（`matchStarted`）再过一遍门禁；不过就不起跑，本局作废，`run.reason = "startRefused"`、`run.refusal = <原因码>`。
- Teleop 再使能之前同样再过一遍；不过就不使能，`run.reason = "teleopRefused"`。
- 任何一次本机停机（下表）都收回同意，并向房主撤回 Ready。
- **房主没接受的同意自己作废**。同意是本机「操作员按了 Ready」的记录，房主认不认另说。开赛之后才到房主的 Ready 会被房主拒绝（`notInLobby`），桥接层当场收回同意并发事件 `readyWithdrawn`（`value = "rejected"`）；房间已经开赛而本机不在那一局的参赛名单里时同样收回（`value = "notListed"`）。不收回的话，回到大厅后本机会一直以为控制权交出去了（手动使能、单机 Practice 被拒 `roomReady`），而房主并不把本机算作 Ready。已在快照里被房主确认过的 Ready 不受别的请求被拒的影响。
- 局次号不比本机处理过的新（重放、迟到、重连后补发）的开赛帧一律不采纳；没有同意的开赛帧一律不采纳。重连之后保持失能、未 Ready，不补入进行中的局次。

**房主没有远程强制使能权**。`room_start_match` 只让房主下发共同时间表与开赛时刻；协议里没有任何能让成员使能的消息，桥接层的 16 个命令里也没有使能、急停、模式、站位同步这类参数。没 Ready 的成员整局零使能，照常收到房间的权威状态。

### 3. 本机停机绝对优先

停机入口（`triggerDisable` / `triggerEstop` / `triggerAutonomousStop` / 停机键上报 / 生命周期边界 / `DSClient` 事件）在 `CoreBridge` 的锁内只做三件事：落下使能位、作废本机联机局次、登记一次失能帧。它们**不碰房间传输**——传输层的调用会阻塞（成员端往房主连接上写最长等一个发送超时；关房、离房要等后台线程退出），一律由桥接层在锁外、排在命令线程之间执行。50 Hz 的状态轮询也不经过那条命令串行锁。

守卫：`Tests/DSCoreTests/MatchRoomBridgeTests.swift` 读源码，断言 `CoreBridge` 的每个停机入口与锁内安全停机函数里没有房间传输的阻塞调用，`MatchRoomBridge.swift` 里带桥接锁执行的三段代码也没有；`app/src-tauri/tests/room_bridge.rs` 断言 16 条房间命令所在的源文件里没有机器人控制类 FFI 调用。

| 触发 | 当帧 | 本机联机局次（`run.reason`） | 房间 |
| --- | --- | --- | --- |
| 失能按钮 / 前台或全局 Return | 失能 + 补发失能帧 | `localDisable` | 留在房间里 |
| 急停 / 前台或全局 Space | 失能 + 锁存 + 补发失能帧 | `localEstop` | 留在房间里；急停复位仍只走既有人工复位流程 |
| Backspace A-Stop（联机赛 Auto 段） | 失能 + 补发失能帧 | `autonomousStop` | 留在房间里 |
| 机器人掉线 | 失能 + 补发失能帧 | `robotLinkLost` | 留在房间里 |
| `DSClient` 自动失能 | 同上 | `autoDisabled` | 留在房间里 |
| 机器人回传远端急停 | 同上 | `remoteEstop` | 留在房间里；机器人清除之前门禁持续拒绝 |
| UI 心跳看门狗触发 | 同上 | `watchdog` | 留在房间里 |
| 全局停机监听失效 / 回环豁免失效 | 同上 | `globalStopLost` | 留在房间里 |
| 睡眠 / 锁屏 / 切换用户 / 熄屏 | 同上 | `lifecycleSystemSleep` / `lifecycleScreenLocked` / `lifecycleUserSwitch` / `lifecycleDisplaySleep` | 留在房间里，Ready 撤回；醒来不自动恢复使能 |
| 退出 / 关窗 | 同上 | `lifecycleAppQuit` / `lifecycleWindowClosed` | 房间收掉：房主先关房再停监听，成员先离房再断链 |
| 房主失联 | 同上 | `roomHostLost` | 留在房间里等房主回来（原身份接回，保持未 Ready） |
| 房主关房 | 同上 | `roomClosed` | 离开房间 |
| 被房主移出本局 / 快照自相矛盾 | 同上 | `roomDroppedByHost` / `roomInconsistentHostState` | 凭原身份接回 |
| 比赛中途主动离房 | 同上 | `roomLeftRoom` | 离开房间 |
| 本机错过统一开赛时刻 | 从未使能 | `startMissed` | 凭原身份接回，不补入 |

「当帧」= 处理该事件的同一刻，控制环读到的快照里使能位已经落下；调用返回时即成立，不排在任何房间网络操作之后。不认识的停机原因一律按 `safetyStop` 作废联机局次（往失能方向走）。

### 4. 真实时间线

- **成员**：采纳同步开赛后，由 `MatchRoomClient` 的单调本机时间线推进，输出 `matchArmed → matchStarted → phaseChanged(transition) → phaseChanged(teleop) → matchEnded`，桥接层照单执行，与 `PracticeSequencer` 的阶段语义对齐：Auto 使能（Autonomous）→ 过渡段失能（不中止）→ Teleop 使能（Teleoperated）→ 结束当帧失能、补发失能帧、释放运行态锁。
- **房主**：房主权威不发自己的 `matchArmed`。`room_start_match` 成功后桥接层从权威快照读出这一局，房主自己也只在 Ready 同意存续时武装，之后与成员走同一条时间线。房主本机停机（例如锁屏）只停自己的车，房间里那一局照常走完。
- **站位**：开赛那一刻把房间分配的站位同步到本机 `alliance`；开赛之前本机站位不动。入房时房主自动把第一个空着的站位分给新成员（房主自己是 red1）。
- **精度**：驱动周期 50 ms（`min(max(20 ms, min(等待开赛重发周期, 心跳周期) / 4), 心跳周期)`），再加控制环自己的发送周期。两台机器人在同一时刻起跑与结束，实测相差在 0.35 秒以内；不要把它当实时保证。

### 5. 联机运行态与单机 Practice 严格互斥

以下任一成立时 `room.controlsLocked` 为 `true`，`configLocked` 同步为 `true`：

- 本机局次 `armed` 或 `running`；
- 本机中止了这一局（`run.state = "aborted"`），但房间里那一局还没结束——直到 `matchEnded`（或离房、房主失联）为止；
- 房间的权威状态是武装或进行中——**本机参不参赛都一样**，没 Ready 的成员在整局期间同样被锁。

锁定期间（全部在后端强制，与界面是否禁用按钮无关）：

| 操作 | 结果 |
| --- | --- |
| `core_configure`（队号 / 手动 IP / 协议） | 拒绝 |
| `core_request`（重启 roboRIO / 重启代码） | 拒绝 |
| `core_set_control` 改模式 / 改站位 | 拒绝；带被拒的模式 / 站位的请求不算失能指令（与单机 Practice 同规矩） |
| `core_set_control` 的 `enabled: false` | **永远畅通**：机器人使能中就一律失能，并作废本机联机局次。带过期模式 / 站位的失能请求照常失能，被拒的模式 / 站位不改 |
| `core_practice_start` | 拒绝，原因码 `roomMatchActive` |
| 手动使能 | 拒绝，原因码 `roomMatchActive` |

Ready 之后（还在大厅）手动使能与单机 Practice 被拒，原因码 `roomReady`。本局结束、取消 Ready，或房主没接受 / 不再把本机算作 Ready（事件 `readyWithdrawn`）之后恢复。

### 6. 锁与线程

- 传输层的本地操作可能阻塞，只在桥接层的命令串行锁上、`CoreBridge` 的锁之外调用。停机入口与 50 Hz 轮询都不经过那把串行锁，所以永远不会排在一次卡着的房间网络操作后面。
- 传输层回调在它自己的后台线程上发出，经一个入口交给 `CoreBridge`，在锁内逐条裁决，锁外补发失能帧。
- 退出 / 关窗时的房间收尾、停机之后撤回 Ready、房间结束后回收空闲链路：锁内只登记，锁外排到一条后台串行队列上。生命周期回调的调用线程不等后台线程。
- 会话对象的读写在桥接层自己的会话锁（`stateLock`）里，`CoreBridge` 的锁只包在外层（锁序 `operationLock → core.lock → stateLock → transport.state`，#203 起生效）；读它们的视图只拿传输层自己的状态锁，那把锁从不跨着套接字调用持有。宿主的退出收尾（`shutdown`）由桥接层脱离 core 弱引用独立完成，确保释放时必然停掉全部传输与发现线程、发 `roomClosed` 并归还端口。
- 房间结束后传输对象迟到的输出不认（已换掉的传输不算数）。

## 交接契约（第 4 步界面照这里做，不要猜）

### 7. Tauri 命令与 JS 入参

全部 16 条命令都标了 `(async)`，不在主线程上跑（成员端发命令要往房主连接上写，关房 / 离房要等后台线程退出；占着主线程会让 UI 线程心跳排不上队）。全部返回一个 JSON 对象，**不会 reject**：`{ok, code?, detail?, room, …}`。

参数名只用小写单词加下划线，Tauri 2 用 `heck::ToLowerCamelCase` 转成 JS 字段名（`host_ip` → `hostIp`，不是 `hostIP`）。下表的 JS 字段名由 `app/src-tauri/tests/room_bridge.rs` 读 Tauri 自己生成的命令元数据逐字核对。数字一律是 JS `number`（Rust 侧 `i64` / `bool`），越界或类型不对由桥接层回结构化的错误码，不在 IPC 那一层抛异常。可选参数可以省略，也可以传 `null`；`interface` 传空串等同没选网卡。

| Tauri 命令 | JS 入参 | 作用 |
| --- | --- | --- |
| `room_status` | 无 | 完整房间状态（与 50 Hz 状态里的 `room` 同一份） |
| `room_interfaces` | 无 | 可选的比赛网卡 `interfaces: [{name, index, address, broadcast}]` |
| `room_host_create` | `hostName: string`、`interface?: string` | 建房。成功时另带 `roomCode`（6 位数字**字符串**）、`roomPort` |
| `room_discovery_start` | `roomCode: string` | 开始凭房间码在局域网上找房主；结果异步出现在 `room.discovery.hits` |
| `room_discovery_cancel` | 无 | 停止发现，已到的命中保留 |
| `room_join` | `roomCode: string`、`name: string`、`hostIp?: string`、`interface?: string` | 入房。给了 `hostIp` 就直连；没给就用发现结果里该房间码的命中 |
| `room_leave` | 无 | 离房。不在房间里是空操作（`ok: true`） |
| `room_kick_member` | `memberId: number` | 房主移出指定成员（移出名单与当前局次、作废重连凭证、释放站位；不能踢房主自己） |
| `room_set_ready` | `ready: boolean` | Ready / 取消 Ready。取消总是允许 |
| `room_assign_station` | `memberId: number`、`station: number` | 房主给成员换站位（只在大厅） |
| `room_set_edit_grant` | `memberId: number`、`phase: number`、`allowed: boolean` | 房主授予 / 撤销某成员某阶段的时长编辑权（只在大厅；不能授给房主自己） |
| `room_set_duration` | `phase: number`、`seconds: number` | 改时间表。房主随时能改；成员要有该阶段的授权（只在大厅） |
| `room_start_match` | 无 | 房主发起同步开赛。要求房主已 Ready、房间在大厅 |
| `room_abort_match` | 无 | 房主中止本局 |
| `room_return_to_lobby` | 无 | 上一局结束后回大厅 |
| `room_close_room` | 无 | 房主关房（成员先收到 `roomClosed`，当帧失能并中止） |

取值约定：

- `roomCode`：恰好 6 个 ASCII 数字的字符串，**前导零是房间码的一部分**，不要转成整数再补零。
- `name` / `hostName`：非空、UTF-8 不超过 32 字节、首尾没有空白、不含控制字符与换行。
- `hostIp`：IPv4 点分字面量，不做域名解析，不带端口。
- `station`：`0` red1、`1` red2、`2` red3、`3` blue1、`4` blue2、`5` blue3（与 `core_set_control` 的 `alliance` 同一套数字）。
- `phase`：`0` Auto、`1` Transition、`2` Teleop。`seconds`：1–999 的整数。
- `memberId`：房主固定是 `1`，成员按入房先后从 `2` 起、房间内不复用。
- `interface`：取 `room_interfaces` 给出的 `name`。Windows 没有可移植的网卡枚举，清单为空，省略这个参数即可（按系统路由）。不绑指定网卡时，发现广播发往各物理网卡的定向广播地址（与 Wi-Fi 连 Radio、网线连比赛交换机的双网卡布局兼容）。

房间数据的 TCP 端口与局域网发现的 UDP 端口都是 19795（ADR-0020），前端不需要也不能改。

**成员端命令的 `ok: true` 只表示本机的检查通过、请求已经发给房主**（`room_set_ready`、`room_set_duration`）。房主接受与否以随后的 `room.snapshot` 为准（例如 `local.isReady`、时间表变了）；房主拒绝时收到一条 `rejected` 事件（`value` 是房主的原因码，没有 `detail`）。本机状态类的拒绝（`notInRoom`、`alreadyInRoom`、`notInLobby`、门禁原因码等）是当场回复的。房主端的命令都当场裁决。

### 8. 房间状态（`room`）

壳层泵线程每 20 ms 轮询一次状态（`ds_core_poll`），把整份状态 JSON 经 `core://status` 事件推给界面。这份 JSON 里**始终**带着 `room` 字段，不在任何房间里时也在（`role = "none"`）。界面直接读它，不必为刷新另调 `room_status`。

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "RoomStatus",
  "type": "object",
  "required": ["role", "stage", "link", "binding", "run", "ready", "edit", "controlsLocked", "events"],
  "properties": {
    "role": { "enum": ["none", "host", "member"] },
    "stage": { "enum": ["idle", "joining", "rejoining", "inRoom", "hostLost", "hosting"] },
    "roomCode": { "type": "string", "pattern": "^[0-9]{6}$" },
    "port": { "type": "integer" },
    "hostAddress": { "type": "string" },
    "hostName": { "type": "string" },
    "link": { "enum": ["idle", "waiting", "connecting", "connected"] },
    "binding": {
      "type": "object", "required": ["kind"],
      "properties": {
        "kind": { "enum": ["any", "loopback", "interface", "address"] },
        "name": { "type": "string" }, "address": { "type": "string" }
      }
    },
    "memberID": { "type": "integer", "minimum": 1 },
    "local": { "$ref": "#/$defs/member" },
    "snapshot": {
      "type": "object", "required": ["roomCode", "schedule", "state", "members"],
      "properties": {
        "roomCode": { "type": "string" },
        "schedule": {
          "type": "object", "required": ["autoSeconds", "transitionSeconds", "teleopSeconds"],
          "properties": {
            "autoSeconds": { "type": "integer", "minimum": 1, "maximum": 999 },
            "transitionSeconds": { "type": "integer", "minimum": 1, "maximum": 999 },
            "teleopSeconds": { "type": "integer", "minimum": 1, "maximum": 999 }
          }
        },
        "state": {
          "type": "object", "required": ["kind"],
          "properties": {
            "kind": { "enum": ["lobby", "armed", "running", "finished"] },
            "matchID": { "type": "integer", "minimum": 1 },
            "endReason": { "enum": ["completed", "abortedByHost"] },
            "participants": {
              "type": "array",
              "items": { "type": "object", "required": ["id", "name", "station"],
                         "properties": { "id": { "type": "integer" }, "name": { "type": "string" },
                                         "station": { "type": "integer", "minimum": 0, "maximum": 5 } } }
            }
          }
        },
        "members": { "type": "array", "items": { "$ref": "#/$defs/member" } }
      }
    },
    "run": {
      "type": "object", "required": ["state"],
      "properties": {
        "state": { "enum": ["idle", "armed", "running", "finished", "aborted"] },
        "matchID": { "type": "integer", "minimum": 1 },
        "phase": { "enum": ["auto", "transition", "teleop"] },
        "startIn": { "type": "number", "minimum": 0 },
        "remaining": { "type": "number", "minimum": 0 },
        "phaseRemaining": { "type": "number", "minimum": 0 },
        "reason": { "type": "string" },
        "refusal": { "type": "string" }
      }
    },
    "ready": {
      "type": "object", "required": ["consent", "canReady"],
      "properties": { "consent": { "type": "boolean" }, "canReady": { "type": "boolean" },
                      "refusal": { "type": "string" } }
    },
    "start": {
      "type": "object", "required": ["canStart", "canAbort", "canReturnToLobby"],
      "properties": { "canStart": { "type": "boolean" }, "refusal": { "type": "string" },
                      "canAbort": { "type": "boolean" }, "canReturnToLobby": { "type": "boolean" } }
    },
    "edit": { "type": "object", "required": ["auto", "transition", "teleop"],
              "properties": { "auto": { "type": "boolean" }, "transition": { "type": "boolean" },
                              "teleop": { "type": "boolean" } } },
    "controlsLocked": { "type": "boolean" },
    "discovery": {
      "type": "object", "required": ["running", "hits"],
      "properties": {
        "running": { "type": "boolean" },
        "hits": { "type": "array", "items": { "type": "object", "required": ["roomCode", "hostName", "address", "port"],
                  "properties": { "roomCode": { "type": "string" }, "hostName": { "type": "string" },
                                  "address": { "type": "string" }, "port": { "type": "integer" } } } }
      }
    },
    "lastError": { "type": "object", "required": ["operation", "code"],
                   "properties": { "operation": { "type": "string" }, "code": { "type": "string" },
                                   "detail": { "type": "string" } } },
    "events": { "type": "array", "items": { "type": "object", "required": ["seq", "kind"],
               "properties": { "seq": { "type": "integer" }, "kind": { "type": "string" },
                               "value": { "type": "string" }, "detail": { "type": "string" } } } }
  },
  "$defs": {
    "member": {
      "type": "object",
      "required": ["name", "station", "isHost", "isReady", "editGrants", "isConnected"],
      "properties": {
        "id": { "type": "integer", "minimum": 1 },
        "name": { "type": "string" }, "station": { "type": "integer", "minimum": 0, "maximum": 5 },
        "isHost": { "type": "boolean" }, "isReady": { "type": "boolean" },
        "editGrants": { "type": "array", "items": { "enum": ["auto", "transition", "teleop"] } },
        "isConnected": { "type": "boolean" }
      }
    }
  }
}
```

字段说明：

- `role` / `stage`：`none` + `idle` = 不在任何房间里；`joining` / `rejoining` = 已发出入房 / 重连，等房主确认；`hostLost` = 房主失联，仍留在房间里等；`hosting` = 本机是房主。
- `link`：成员到房主的链路。`waiting` 是断了等重连，`connecting` 是正在连。
- `snapshot`：房主权威的房间状态（房主端就是它自己的权威）。`state.kind` 是 `lobby` / `armed`（已下发同步开赛，等统一时刻）/ `running` / `finished`。
- `snapshot.members[]`：每条带 `id`（就是命令里的 `memberId`：房主是 `1`，成员从 `2` 起）。`local` 是本机那一条，不带 `id`；成员端的本机编号在顶层 `memberID`，房主端不输出这个字段（房主的 `id` 固定是 `1`）。
- `run`：**本机**的联机局次，与 `snapshot.state` 不是一回事——没 Ready 的成员整局 `run.state = "idle"`，本机按了 Return 之后是 `aborted` 而 `snapshot.state` 仍是 `running`。`startIn` / `remaining` / `phaseRemaining` 的单位是秒。
- `run.reason`：本机作废这一局的原因码（见第 10 节）；`run.refusal`：起跑或 Teleop 再使能被本地安全门拒绝的原因码。
- `ready.consent`：操作员的 Ready 意图此刻是否仍在（按下之后、到起跑那一刻止，中间没有停机、取消，房主也没有拒收）；`ready.canReady` / `ready.refusal`：现在能不能按 Ready、不能是因为什么。
- `start`：只房主有。`canStart` / `refusal`（`hostNotReady` 或 `notInLobby`）、`canAbort`、`canReturnToLobby`。
- `edit`：本机此刻能改哪几段的时长（房主三段都是 `true`）。
- `discovery`：开始过发现才有。`hits` 按到达顺序，每条是一次命中的房主入口。
- `lastError`：最近一条被拒的命令或入房失败；`operation` 是桥接层的命令名（`host_create` / `set_ready` 这类下划线写法），入房失败（`noResponse` / `inconsistentHost` / 房主的拒绝）时固定为 `join`；`events`：最近 50 条房间事件（环）。

命令返回值：

```json
{
  "type": "object", "required": ["ok", "room"],
  "properties": {
    "ok": { "type": "boolean" }, "code": { "type": "string" }, "detail": { "type": "string" },
    "room": { "$ref": "RoomStatus" },
    "roomCode": { "type": "string" }, "roomPort": { "type": "integer" },
    "interfaces": { "type": "array", "items": { "type": "object", "required": ["name", "index", "address", "broadcast"] } }
  }
}
```

`roomCode` / `roomPort` 只在 `room_host_create` 成功时带，`interfaces` 只在 `room_interfaces` 带。参数体必须是 JSON 对象（无参命令也一样的约定；不是对象回 `invalidArgument`）。`detail`（回复顶层与 `lastError` 里）是给日志看的诊断文本，只作 `code` 之外的补充，**不要直接展示给操作员**：界面按 `code` 出本地化文案。壳层拿不到桥接对象或桥接层答的不是 JSON 时，返回 `{ok: false, code, detail}`、不带 `room`。

### 9. 错误码（`code`）

| 类别 | 错误码 | 中文语义 | English |
| --- | --- | --- | --- |
| 命令本身 | `unknownOperation` | 没有这个房间命令 | Unknown room operation |
| | `invalidArgument` | 参数不是 JSON 对象，或类型、取值范围不对 | Malformed arguments |
| | `invalidRoomCode` | 房间码不是 6 位数字字符串（整数写法会丢前导零） | Room code must be 6 ASCII digits |
| | `invalidName` | 显示名为空、过长或首尾有空白 | Invalid display name |
| | `invalidAddress` | 房主地址不是 IPv4 点分字面量 | Host address must be an IPv4 literal |
| | `invalidPhase` | 阶段不是 0 / 1 / 2 | Phase must be 0, 1 or 2 |
| | `invalidStation` | 站位不是 0–5 | Station must be 0–5 |
| | `invalidDuration` | 时长不是 1–999 的整数 | Duration must be 1–999 seconds |
| | `invalidMember` | 成员号小于 1 或超出范围 | Invalid member id |
| 本机状态 | `notInRoom` | 不在任何房间里 | Not in a room |
| | `alreadyInRoom` | 已在房间里，不能重复入房或建房 | Already in a room |
| | `alreadyHosting` | 已在建房 | Already hosting |
| | `notHosting` | 不是房主，做不了房主的事 | Not hosting |
| | `notInLobby` | 房间不在大厅（上一局没收尾，或比赛已开始） | Room is not in the lobby |
| | `hostLost` | 房主失联，命令发不出去 | Host unreachable |
| | `hostNotFound` | 既没给房主地址、也没有该房间码的发现结果 | No host found for that code |
| | `hostNotReady` | 房主自己没 Ready，不能开赛 | Host is not ready |
| 网卡与套接字 | `unknownInterface` | 指定的网卡不存在或不可选 | Unknown interface |
| | `interfaceUnsupported` | 这个平台不支持按网卡绑定 | Named-interface binding unsupported |
| | `bindFailed` | 端口被占，绑不上 | Port already in use |
| | `socketFailed` | 建套接字 / 监听失败 | Socket failure |
| | `discoveryFailed` | 发现启动失败 | Discovery failed to start |
| 本地安全门（与状态里的 `enableRefusal` / `practiceRefusal` 同名） | `remoteEstop` | 机器人回传急停 | Remote E-Stop reported by the robot |
| | `estopLatched` | 本地急停锁存 | Local E-Stop latched |
| | `notConnected` | 未连接机器人 | Not connected to the robot |
| | `watchdogUnhealthy` | UI 心跳看门狗不健康 | UI watchdog unhealthy |
| | `globalStopUnavailable` | 全局停机监听未就绪，且不在回环探针豁免内 | Global stop listener unavailable |
| | `practiceActive` | 单机 Practice 进行中 | Practice in progress |
| | `enabled` | 机器人已使能 | Robot already enabled |
| | `configChanging` | 连接配置变更在途 | Connection reconfiguration in progress |
| 联机占用 | `roomReady` | 已 Ready，控制权交给联机时间表 | Control handed to the room timeline |
| | `roomMatchActive` | 房间里的比赛武装或进行中 | A room match is armed or running |
| 房主权威的拒绝（原名） | `forbidden` | 只有房主能做 | Host-only operation |
| | `notAMember` | 不是本房间的在册成员 | Not a member of this room |
| | `roomNotFound` | 房间码不匹配，或那台电脑没开放房间 | Room not found |
| | `roomFull` | 房间满了 | Room full |
| | `notEditable` | 没有该阶段的时长编辑权，或房间不在大厅 | Not editable |
| | `stationOccupied` | 站位已被占用 | Station occupied |
| | `unknownMember` | 没有这个成员 | Unknown member |
| | `startNotAllowed` | 房主未 Ready，或房间不在大厅 | Start not allowed |
| | `noActiveMatch` | 没有可中止的局次，或上一局还没收尾 | No active match |
| | `unknownResumeToken` | 重连凭证不属于任何保留中的成员 | Unknown resume token |
| | `invalidRequest` | 命令字段不合法 | Invalid request |
| 壳层 | `coreUnavailable` | 桥接对象拿不到（C ABI 分配失败） | DSCoreFFI unavailable |
| | `bridgeError` | 桥接层没给出合法回答 | Bridge error |

只出现在 `room.lastError` / `room.events` 里、不作为命令返回的：`noResponse`（等不到房主回应）、`inconsistentHost`（房主确认入房时发来的快照自相矛盾）、以及异步到达的房间拒绝（例如成员改时长被房主拒，事件 `rejected` 的 `value` 是上表的原因码）。

### 10. 本机作废联机局次的原因码（`run.reason`）与事件

`run.reason`（`run.state = "aborted"` 时）：

| 原因码 | 中文语义 | English |
| --- | --- | --- |
| `localDisable` | 本机失能（Return / 失能按钮） | Local disable |
| `localEstop` | 本机急停（Space / 急停按钮） | Local E-Stop |
| `autonomousStop` | 本机 A-Stop（Backspace） | Local A-Stop |
| `lifecycleAppQuit` / `lifecycleWindowClosed` | 退出 / 关窗 | App quit / window closed |
| `lifecycleSystemSleep` / `lifecycleScreenLocked` / `lifecycleUserSwitch` / `lifecycleDisplaySleep` | 睡眠 / 锁屏 / 切换用户 / 熄屏 | Sleep / screen locked / user switch / display sleep |
| `robotLinkLost` / `autoDisabled` | 机器人掉线 / Driver Station 自动失能 | Robot link lost / auto-disabled |
| `remoteEstop` / `watchdog` / `globalStopLost` | 远端急停回传 / 看门狗 / 全局停机监听失效 | Remote E-Stop / watchdog / global stop lost |
| `startRefused` / `teleopRefused` | 起跑或 Teleop 再使能被本地安全门拒绝（原因见 `run.refusal`） | Start / Teleop re-enable refused by the local gate |
| `startMissed` | 本机错过统一开赛时刻 | Start time missed |
| `roomHostLost` / `roomClosed` | 房主失联 / 房主关房 | Host lost / room closed |
| `roomDroppedByHost` / `roomInconsistentHostState` / `roomLeftRoom` | 被房主移出本局 / 房主快照自相矛盾 / 比赛中途离房 | Dropped by host / inconsistent host state / left the room |
| `safetyStop` | 其它未归类的安全停机 | Safety stop |

`room.events[].kind`：`stage`（`hosting` / `idle`）、`joined`（`value` = 本机成员号）、`reattached`、`joinFailed`（`value` = `noResponse` / 房主的拒绝原因码 / `inconsistentHost`）、`rejected`（`value` = 原因码；命令当场被拒时 `detail` 是那条命令的桥接层命令名，异步到达的房间拒绝没有 `detail`）、`matchArmed`、`matchStarted`、`phaseChanged`（`value` = `transition` / `teleop`）、`startMissed`、`matchEnded`（`value` = `completed` / `abortedByHost`）、`localAbort`（`value` = `run.reason`）、`safetyAbort`（`value` = `run.reason`）、`hostLost`、`roomEnded`（`value` = `closedByHost` / `hostLost` / `left` / `reservationLost` / `inconsistentHostState`）、`discovery`（`value` = `started` / `hit`）、`readyWithdrawn`（`value` = `rejected` 房主拒收了本机的 Ready / `notListed` 房间已开赛而本机不在参赛名单里 / `notInRoom` 本机已不在房间里（入房失败、被移出后重连中），同意已收回：界面要提示操作员重新 Ready）。

音效走 50 Hz 状态里原有的事件环（`kind = "sound"`），取值与单机 Practice 相同：`matchStart`、`autoEnd`、`teleopStart`、`matchEnd`、`matchStopped`（本机作废联机局次时）。

### 11. 对第 4 步界面的要求

- **门禁原因码必须展示**，不要自己另算一套：Ready 按钮读 `room.ready.canReady` / `room.ready.refusal`；使能按钮读 `canEnable` / `enableRefusal`；Practice 读 `canStartPractice` / `practiceRefusal`。起跑或 Teleop 被本地安全门拒绝时，把 `run.refusal` 连同「本局已作废」一起给操作员看。
- **`controlsLocked` 为真时**按第 5 节禁用对应的控件，并在控件旁给出原因（联机赛进行中）。后端一样会拒绝，禁用只是让操作员看得懂。
- **倒计时与阶段**读 `room.run`（`startIn` / `phase` / `phaseRemaining` / `remaining`），不要在界面里另起计时器推算开赛时刻。
- **成员列表**读 `room.snapshot.members`：`isConnected` 为假的是失联成员，身份保留一段时间等重连，站位不释放。`isReady` 只在大厅里有意义；本机是不是 Ready 以 `local.isReady` 为准，不要用 `ready.consent` 画对勾。
- **`readyWithdrawn` 事件要提示**：本机的 Ready 被房主拒收，或房间已经开赛而没有本机。同意已经收回，提示操作员重新 Ready；**不要自动重发**。
- **发现**：`room_discovery_start` 立刻返回，命中异步到 `room.discovery.hits`；`discovery.running` 变假即搜索结束（默认 1.5 秒）。给操作员「手填房主 IP」的入口，`hostIp` 只接受 IPv4 点分字面量。
- **「踢人」由房主调用 `room_kick_member { memberId }`**（不能踢房主自己 `memberId = 1`）。被踢成员立即失能并中止本局、重连凭证作废并退回入口（事件 `roomEnded / reservationLost`），站位立即释放。
- 房间码全程当字符串处理，输入框不要自动转整数、不要去掉前导零。

## 验证

先红后绿：接口桩提交上 15 组 Swift 用例全红（265 条检查 56 条失败），Rust 两条回环用例红；实现之后全绿。实现转绿之后，又经 C ABI 在真实回环上取了一批状态 JSON 样本逐项对照本契约，查出两处（非对象参数体被无参命令收下、开赛之后才到的 Ready 同意不自收），各按先红后绿补了用例与修复（第 ⑮ 组补严、第 ⑯ 组新增）；随后按 Issue #197 先红后绿补齐房主踢人（第 ⑰ 组新增，覆盖大厅与运行中踢人、即时失能、凭证作废、站位释放与越权拒绝）。再随后按 Issue #199–#203 先红后绿补齐第 ⑱–㉒ 组：跳过过渡段直接进 Teleop 被拒时当帧失能并补发失能帧、`practiceStop` 中止活跃联机局次（⑱）；联机武装倒数与过渡段的全局停机键、停机监听 / 探针失活覆盖联机态（⑲）；开赛命令持 `core.lock` 调 `roomNoteMatchArmedLocked`、先冲刷挂起的 Ready 撤回、停机瞬间开赛被拒不广播、并发压测与源码静态守卫（⑳）；武装倒数期取消 Ready 到开赛点零使能、`hostLost` 契约与踢出后 Ready 对账清零（㉑）；真实回环上错过开赛 / 被移出后经权威快照对账解锁，宿主直接释放（不调 stop 与 stop 后释放两种路径）成员收到 `roomClosed`、端口可立即重绑（㉒）。Rust 侧相应补了心跳载荷驾驶态单测：联机 `room.run.state` 为 `armed` / `running` 时 `practice` 为真（Issue #200）。

- `Tests/DSCoreTests/MatchRoomBridgeTests.swift`，22 组：Ready 与同步开赛的门禁（逐项原因码）；时间线 Auto → Transition → Teleop → 自动失能；起跑 / Teleop 那一刻门禁不过零使能；房主关房 / 退出 / 失联与本机 Return / 停机键 / 急停 / A-Stop 当帧失能（调用返回时快照已清使能，入口 0.2 秒内返回）；机器人掉线 / 远端急停 / 看门狗 / 全局停机失效 / 回环豁免失效；四个未 Ready 或门禁不过的成员整局零使能（两局）；重连后过期与进行中局次的开赛帧拒绝；联机运行态与单机 Practice 互斥及配置锁、维护操作锁；六种生命周期边界；房主无远程使能权；重连凭证不泄露（状态与日志里没有，旁听成员的链路上也没有别人的入房确认）；参数校验（含 `[]`、`null`、标量这些非对象参数体）、网卡清单与端口冲突；真实回环两节点端到端三局（隔离端口 UDP 12810 / 12820）；C ABI 入口与源码守卫（含 #201 的持锁调用守卫）；晚到的 Ready 被房主拒收后同意自己收回；房主踢人（大厅与运行中）；跳过过渡段直接进 Teleop 被拒的当帧失能与失能帧补发（#199）；联机武装 / 过渡段的全局停机键与停机监听 / 探针失活（#200）；开赛命令持锁、停机瞬间回归与并发压测（#201）；武装期取消 Ready 到点零使能与 hostLost / 踢出对账（#202）；真实回环错过开赛 / 被移出后快照对账解锁与宿主释放收尾（#203）。
- `app/src-tauri/tests/room_bridge.rs`，11 条：命令名与 JS 键名对照 Tauri 生成的元数据、`generate_handler!` 注册清单、参数只用小写单词、房间命令不碰机器人控制、文档里的载荷原样到达桥接层、拼错的字段被拒而不是被吞、两座 `Core` 经真实回环走完建房 → 发现 → 入房 → 站位 / 授权 / 时长 → 踢人 → 关房、错误调用的结构化返回、心跳载荷的驾驶态判定（联机 `armed` / `running` 计入 `practice`，Issue #200）。
- 既有 `CoreBridgeSafetyTests` 15 组 324 条检查不变。

## 暂定项与已知边界

- **「踢人」复用协议 v1 既有机制**：房主调用 `room_kick_member` 在权威状态机中摘除目标成员（同步移出当前局次、作废重连凭证、释放站位）并广播新快照，传输层排空快照后以 `.memberRemoved` 关闭该成员连接；被踢成员收到不含自己的快照或断链后立即失能并中止本局，凭旧凭证重连被拒 `unknownResumeToken` 后以 `roomEnded / reservationLost` 退出房间（不新增线缆帧类型，与 ADR-0017 / ADR-0020 保持二进制兼容）。
- **回环与端口参数只给测试和 C ABI 用**，不在 JS 契约里：桥接层命令接受 `loopback`（只绑 127.0.0.1、发现走单播）、`port`、`timeout`。生产路径一律绑默认端口 19795、按系统路由或指定网卡。回环上发现应答不做同源限速（所有成员同一个地址），真实网络上同一来源两次应答至少间隔 0.2 秒。
- 房间时间参数仍是 ADR-0017 的默认值（开赛提前量 5 秒、心跳 1 秒、失联判定 5 秒、身份保留 120 秒），未经真实局域网实测。
- 本机中止之后、房间里那一局结束之前运行态锁继续生效（第 5 节）。这是一条从紧的取舍：本机仍在那一局里，只是不再使能。
- 「房主拒收了本机的 Ready」是按拒绝原因码推断的（拒绝帧不带请求号）。极窄的竞态下会误判：本机的 Ready 与另一条请求（改时长）同时在途，房主恰好在两条之间开赛，那条改时长被拒 `notInLobby`，本机把自己其实已被接受的 Ready 收回——于是不武装、整局零使能，`ready.consent` 为假、事件 `readyWithdrawn / rejected`。往失能方向走，操作员重新 Ready 即可。
- 单播重连凭证不防窃听（同一网段上的恶意设备不在 v1 的防护范围内，见 ADR-0017）；本条保证的是它不出现在任何状态 JSON 里、也不落到别的成员链路上。
- **没有验证的**：真实双网卡与真实局域网（并发发现、广播可达性、丢包下的开赛同步）、真实机器人、Windows 与 Linux 桌面上的真实运行（这两个平台只有类型层面的交叉检查与本机单元用例）、第 4 步界面。

## 影响

- Tauri 壳从此具备完整的房间命令通道，安全判断仍只在 `CoreBridge` 一处。前端在接线之前看不到任何变化：50 Hz 状态里多了一个 `room` 字段，其余不变。
- `CoreBridge.Refusal` 新增 `roomReady`、`roomMatchActive`、`notInRoom`、`hostLost`、`notInLobby`；既有的原因码含义不变。
- 新增应用层源文件 `Sources/DSCoreFFI/MatchRoomBridge.swift`、`app/src-tauri/src/room.rs`、`app/src-tauri/tests/room_bridge.rs`、`Tests/DSCoreTests/MatchRoomBridgeTests.swift`，各验证脚本的清单与源码守卫同步更新。
- 房间传输仍然不接入任何控制路径：它没有任何使能、急停、模式或 Radio 配置，`MatchRoomBridge.swift` 不写控制快照、不碰机器人配置、不依赖界面框架（源码守卫盯着）。
