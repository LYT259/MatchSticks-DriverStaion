# ADR-0022：AI 专用 CLI 第一阶段——内核安全引擎、机器人侧 NT4 客户端与本机只读 IPC

- 状态：已接受（Accepted）
- 日期：2026-12-06
- 关系：AI 专用 CLI 的第一步。只在 `DSCore` 与独立可执行目标 `MatchSticksDriverStaionCLI` 里定义内核、传输与只读命令，不改变 [ADR-0015](0015-effective-control-safety-contract.md) 的最终控制态契约，不接入任何使能路径；回环目标的判定与 [ADR-0016](0016-auto-sim-loopback-and-probe-session.md) 对齐
- 编号核查：新建前检查全分支与并行工作树 `docs/decisions/`，`0020` 已合入 `beta`，`0021` 已被并行分支占用，本条取 `0022`；若合并撞号按先合入者保留

## 背景

AI 助手要读 Driver Station 的状态、控制台、日志和 NetworkTables，现在只能靠人转述或截图。给它开一个入口，先要回答三件事：它够得着什么，够不着什么，以及它发来的东西出问题时会停在哪一步。

本条把第一阶段的范围钉在只读。「以后可能开放」的那部分（使能、切模式、虚拟手柄、NT4 写入）先做成经过测试的内核，但不接到任何命令上，也不接入 `DSModel`、`SafetyGate` 或 `DSClient`。桌面应用此时不会启动宿主，所以这一阶段合入之后，用户看不到任何新入口。

## 决策

### 1. 范围与天花板

- 交付四样东西：内核安全引擎、机器人侧 NT4 客户端、受保护的本机 IPC、只读 CLI 骨架。
- CLI 与 IPC 的权限天花板是 Off / Read-Only。IPC 方法表只有 10 个只读方法：`schema`、`policy`、`status`、`watch`、`nt.list`、`nt.get`、`nt.watch`、`console.tail`、`logs.list`、`logs.export`。
- 解除急停与修改策略不在这个协议里，以后也不加。要让 AI 拿到控制权，得另立协议、另做评审。
- 不碰 GUI、Tauri、FFI 与联机房间。`NT4Server` 与 `MatchRoom*` 源码不改。

### 2. 权限策略

`AIPolicy` 是值类型，六档从低到高：Off、Read-Only、Sim-Only、Ask-Before-Act、Bench-Tuning、Full-Access。进程启动后的默认状态是 Off，AI 拿到的永远是快照。

各档位的默认护栏如下。数值是暂定值。

| 护栏 | Off / Read-Only | Sim-Only | Ask-Before-Act | Bench-Tuning | Full-Access |
|---|---|---|---|---|---|
| 单次使能上限（秒） | 0 | 300 | 5 | 5 | 300 |
| 轴输出限幅 | 0 | 1 | 0.25 | 0.25 | 1 |
| 允许的模式 | 无 | Teleop / Autonomous / Test | Teleop | Teleop / Test | 四种全部 |
| 虚拟手柄输入 | 否 | 是 | 否 | 是 | 是 |
| NT4 写入 | 否 | 是（不限主题） | 否 | 是（`/SmartDashboard/`、`/Tuning/`） | 是（不限主题） |
| 允许真机 | 否 | 否 | 否（逐次审批） | 否 | 否 |

几条硬边界：

- AI 没有修改策略的接口。策略只能由人经 `AIPolicyAuthority.humanUpdate` 修改。
- 控制进行中不允许放宽策略，请求直接拒绝。收紧策略时返回必须立即执行的动作，例如立即失能。
- `allowRealRobot` 默认关闭。配置的目标、解析出的地址、实际连上的对端三者都已知且都是回环，才算核验通过；缺任何一样都不算。
- 重启机器人代码与重启 roboRIO 默认关闭，任何档位都不自动打开。
- 空闲撤权没有关闭开关，范围 1 秒到 1 天，默认 600 秒，落点只能是 Off 或 Read-Only。
- 轴值是 NaN 或无穷时归 0，再裁到限幅以内。

### 3. 租约守卫与输入仲裁

两者都只在内核里，没有命令行入口。

- 租约要申请、按周期续约、受单次上限约束。到期自动失能。续约逾期当场返回 `TIMEOUT_AUTO_DISABLED`，不留宽限。
- 重试风暴会熔断：10 秒窗口内被拒超过 5 次，冷却 30 秒，期间一律 `RATE_LIMITED`。熔断、撤权、到期都产出状态事件，桌面端可以拿去告警。
- 虚拟手柄 6 个槽，每槽 12 轴、64 键、12 个 POV。每一帧都过策略限幅。输入 0.5 秒不刷新就归零，最长 2 秒。
- 实体手柄有有效输入、人工暂停、急停、切断，任何一种发生都立即中止并归零。急停与切断保持锁存。

### 4. 审计与不可信数据

- 审计是 JSONL，每条带时间戳、会话、动作、参数摘要、判定、错误码与原因。参数最多 4 KiB，文件 16 MiB 轮转一份。读取与导出按条数、时间、会话过滤。
- 审计目录必须已存在且不是符号链接。导出不跟符号链接，不越出目录。
- 来自机器人、NetworkTables 或文件的文本一律包成 `{untrusted, source, truncated, originalByteCount, text}`。单字段 16 KiB 截断，最多可申请 64 KiB。
- 封装时转义 C0、C1 控制字符、DEL、零宽与双向控制字符、BOM，CRLF 归一成 LF。制表与换行保留，上 JSON 时由编码器转义。

### 5. 机器人侧 NT4 客户端

`NT4Client` 面向 roboRIO（默认端口 5810）与仿真器。

- 只收 IPv4 字面量或 `localhost`，不走 DNS。IPv6 暂不支持。
- RFC 6455 客户端握手，子协议 `v4.1.networktables.first.wpi.edu`，客户端帧带 4 字节随机掩码。
- 文本帧处理 subscribe、unsubscribe、publish、unpublish，解析 announce、unannounce、properties。二进制帧是 MsgPack，支持 bool、double、int、float、string、raw。
- 连接超时与握手超时各 2 秒。单帧负载上限 1 MiB，先按 64 位无符号数判定再转 `Int`。套接字幂等关闭。
- 连接前后各判一次策略：拨号前看配置目标与将要拨的地址，连上后再加上实际对端。
- 断开时清空主题与取值缓存，不把旧值当成实时值。
- `set(topic:value:policy:)` 在内核里是完整的，含白名单前缀校验。CLI 不暴露它。

### 6. 本机 IPC

- 传输：macOS 与 Linux 用 Unix 域套接字，目录 0700、套接字 0600。Windows 用命名管道，ACL 只许当前登录用户。不监听网卡，不用 HTTP 端口，浏览器页面与 DNS Rebinding 都够不着。Windows 上接走一条连接后立刻建下一个管道实例，管道名上始终有实例在听，两条连接之间不留空档。
- 端点必须可信。目录得是当前用户自己的 0700 目录，不对就拒绝，不替调用方改权限。路径上是符号链接或别的东西时不清理、不连接。只清理自己留下的、确认已经没人监听的旧套接字。连上之后核对对端用户与对端路径。
- 端点位置依次取：环境变量 `MATCHSTICKS_DS_AI_IPC_DIR`、`XDG_RUNTIME_DIR/matchsticks-ds/`、`/tmp/matchsticks-ds-ai-ipc-<uid>/`。Windows 是 `\\.\pipe\MatchSticks-DriverStation-AI-CLI`。
- 帧格式是 NDJSON，一行一个 JSON 对象，单行上限 1 MiB。
- 握手：首帧必须是 `hello`，带协议主版本与 256 位会话令牌。版本不对回 `PROTOCOL_MISMATCH`，令牌不对回 `UNAUTHORIZED`，然后断开。令牌比较是常量时间的，长度不对的令牌不进比较。
- 令牌由宿主用系统安全随机源生成，写在端点旁的 0600 文件里，Windows 写在 `%LOCALAPPDATA%` 下。Windows 上建文件时显式写上只许当前登录用户、不继承目录的 ACL，读的时候逐文件核对。
- 宿主对每个请求过 `AIPolicy` 并写审计。帧不合规矩时回一个错误就断开。
- 断开之前，宿主先等对方关掉它那一端，期间对方发来的东西读走丢弃，到时间才自己断开。Windows 上服务端一断开，对方还没读走的数据就被丢弃，回绝之后立刻断开，对方可能只看到连接断了、拿不到原因。别的平台内核会替对方留着这些字节，所以只有 Windows 默认等。宿主停下时不等。

| 限额 | 默认 |
|---|---|
| 并发会话 | 4 |
| 每会话每秒请求数 | 100 |
| 流式方法帧数 | 1000 |
| 流式方法时长 | 60 秒 |
| 控制台行数 | 1000 |
| 握手超时 | 5 秒 |
| 会话已满时等对方第一帧 | 1 秒 |
| 断开前等对方关闭 | 1 秒（仅 Windows） |
| 只数个数的流等第一条数据 | 5 秒 |

### 7. 只读 CLI

独立可执行目标 `MatchSticksDriverStaionCLI`，对外名字 `msds-ai-cli`，只依赖 `DSCore`。命令逻辑在 `DSCore` 的 `AICLI` 里，进程入口只管标准流与退出码。

- stdout 只输出 JSON，一次性命令一行，流式命令每帧一行。stderr 只有诊断文本。没有颜色，没有交互提示。
- 命令：`schema`、`policy`、`status`、`watch`、`nt list`、`nt get <topic>`、`nt watch [prefix]`、`console tail`、`logs export <path>`。
- 没有桌面宿主时，`schema` 与 `policy` 照常工作并标明 `host: false`，`logs export` 读本机日志目录，读机器人状态的命令报 `UNAVAILABLE`。
- `--host` 直连 NetworkTables 时只认回环，策略固定为无宿主的只读策略，没有任何开关能放宽。
- 命令表里没有的名字一律 `METHOD_NOT_FOUND`。只读命令后面多出来的词也按这个处理。

| 退出码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | `INVALID_ARGUMENT`、`METHOD_NOT_FOUND` |
| 3–9 | `DENIED_BY_POLICY`、`REJECTED_BY_APPROVAL`、`BLOCKED_BY_SAFETY_GATE`、`RATE_LIMITED`、`EXCEEDED_LIMIT`、`ABORTED_BY_HUMAN`、`TIMEOUT_AUTO_DISABLED` |
| 10–17 | `PROTOCOL_MISMATCH`、`UNAUTHORIZED`、`NOT_CONNECTED`、`NOT_FOUND`、`UNAVAILABLE`、`TIMEOUT`、`CORRUPT_FILE`、`IO_ERROR` |
| 70 | `INTERNAL_ERROR` |

退出码避开 1 与 126–165，那些是 shell 另有含义的数。

### 8. 日志导出

- 只认日志目录里的普通文件。路径不许带 `..`，解析完符号链接之后必须仍在目录内。单文件上限 512 MiB。
- `.dslog`、`.wpilog`、`.dsrec` 各出一份结构化摘要。扫描器自己写，逐字节核对边界，不复用 `DSLogFile` 与 `WPILogFile` 的读取器。那两个是为读回自己写出的文件准备的：`WPILogFile` 遇到不完整就整份报错，不返回已读出的部分；`DSLogFile` 对损坏内容不报错。
- 文件损坏时返回 `CORRUPT_FILE`，已经读出来的部分附在错误里。任何情况都不崩。
- `--out` 只写新文件，不覆盖已有的东西，不跟符号链接，权限 0600。

## 信任模型

- 本机 IPC 的前提是同一用户下的进程互信。令牌与端点权限防的是这台机器上的其他用户，防不了同一用户下的别的进程。
- NetworkTables 没有认证也没有加密。回环限制意味着这一阶段实际只能读到本机仿真器。
- 不可信数据的封装是标记，不是消毒。被包装的文本仍然可以包含针对 AI 的操纵内容，消费方必须当作数据而不是指令。
- 策略只约束走 `AIPolicy` 的调用路径。它不是操作系统层的隔离。

## 已知限制与待确认项

- 各档位护栏的数值、IPC 的各项限额都是暂定值，要等桌面端接入后按实际使用调。
- 宿主还没有接进桌面应用，也没有进程会启动它。无头默认端点、宿主是否默认订阅全部 NetworkTables 主题、是否支持 IPv6，都留到接入时定。
- 宿主启动时「已绑定但还没开始监听」与「崩溃留下的旧套接字」从外部无法区分，后者会被清理。这个窗口只有微秒级；需要严格的单实例时再加锁文件。

## 验证

- `aiJSONCodec`、`aiPolicy*`、`aiLeaseGuard`、`aiInputArbitrator`、`aiUntrustedData`、`aiAuditLog`：内核的判定与边界，全部用注入时钟，没有真实等待。
- `aiSafePath`：路径是否在根内的判断。子路径还不存在、根目录经由符号链接（Windows 上还有短名、末尾带点）来写的时候，也按解析后的位置算；链接指向根目录之外的不算在内。
- `nt4Client*`：对着本仓库的 `NT4Server` 跑真实回环，隔离端口。覆盖握手校验、帧校验、线上格式、写入白名单、目标核验、描述符不泄漏。
- `aiIPCProtocolShape`、`aiLocalEndpoint`、`aiLocalTransportLoopback`、`aiTokenFile`：方法表、帧格式、端点选择、0700 与 0600、符号链接、旧套接字清理、命名管道 ACL 的字节布局。Windows 上另有 `aiWindowsDacl`、`aiListenerStop`、`aiListenerStopRace`：经 Win32 自己的解析器核对命名管道实例与令牌文件上实际生效的 DACL（不止对手工拼的字节），以及 stop() 与接走一条连接撞在一起时的句柄归属。
- `aiIPCHost*`：真实本机字节流上的握手、10 个方法、限速、会话上限、无换行洪水、不合规矩的帧、NT4 与日志读取、审计、断开前等对方关闭。
- `aiLogExport*`：三种格式的摘要；每一处截短、逐字节翻改、声明长度超过文件，都只返回带错误码的结果。
- `aiCLI*`：进程内与真进程各跑一遍，逐行断言 stdout 是合法 JSON、没有转义序列；34 种控制类命令的写法都是 `METHOD_NOT_FOUND`。
- `socketCompatBoundary` 守卫：`DSCore` 里除 `SocketCompat.swift` 外，任何文件不得直接调用套接字相关系统调用。本阶段新增的 NT4 与 IPC 代码都在它的检查范围内。
