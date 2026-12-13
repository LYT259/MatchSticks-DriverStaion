# ADR-0025 桌面宿主的 AI 控制、人工审批与监控契约

- 状态　已接受（仅限软件与回环仿真，桌面界面和整阶段验收另行进行）
- 日期　2026-12-13
- 依据　[ADR-0021](0021-tauri-shell-safety-parity.md)、[ADR-0022](0022-ai-cli-core-and-ipc-contract.md)、[ADR-0023](0023-ai-cli-phase2-sim-and-run-step.md)、[ADR-0024](0024-multiplayer-room-tauri-host-bridge.md)
- 编号　建档前核对各分支和 `origin/beta` 的决策目录，最大号为 0024。

## 1. 决策与信任边界

桌面操作员需要在机器人控制环仍然运行时撤销 AI 权限。审批、最终使能位、实际对端和失能补帧必须由同一宿主协调。启动时权限为 `off`，没有监听器，不读取无头宿主的策略文件。人工选定策略后另行启动受保护的本机监听。进程重启、关窗或切断均不恢复上次授权。

SwiftUI 宿主可直接持有 DSCore 的 `AIDesktopControl` 和 `AIDesktopServer`，在已有控制快照的互斥区内实现 `AIDesktopDelegate`，使用下文的状态与停机约定。Tauri 通过唯一的 `CoreBridge` 共享手动、练习赛和联机控制链。不得另起一套能独立使能的控制环。两个界面均需明确的人工操作才能提交权限档位、勾选框、数值、审批、暂停、恢复和切断。监控数据只能按不可信文本呈现，不得据其内容自动调用命令。

CLI 的本机 IPC 沿用 ADR-0022 的受保护端点、握手、方法表与字段白名单。监听器先取得端点再发布凭据，重复停止不摘除后继实例的端点（#261）。桌面握手的 `policy.desktop=true` 表示支持等待人工审批。命令表永久排除 `policy_set`、`estop_reset`、审批与整套人工管理操作。IPC 的 `disable` 可以终止 AI 正在执行的操作，不能复位急停、批准请求、改策略或恢复控制。

本阶段允许 `off`、`readOnly`、`simOnly` 和仅作用于仿真的 `askBeforeAct`。拒绝 `benchTuning`、`fullAccess`、真机授权与重启类授权。控制仅支持 NI、显式配置的 IPv4 回环地址 `127.0.0.1` 与同一实际应答对端。NT4 单独核查连接对端。自动发现、主机别名、非回环地址和探针豁免均不能授予 AI 控制。单机练习赛、脚本实验、重启和真机调参不在桌面控制子集内。

## 2. 安全裁决和时序

1. 运行态锁同时检查本机使能、机器人回报使能、实体操作、AI 租约、在途写入、审批、配置或失能补帧在途、练习赛、联机 Ready 和局次占用。放宽档位、解除逐次审批、扩大数值范围、增加模式或写入权限、恢复闲置撤销和人工恢复均须空闲。混合变更含任何有效放宽即按放宽检查。降至只读或关闭始终可撤权。
2. 建立控制权限、批准、消费与实际使能分开校验。控制前核对生命周期监听、真实全局停机就绪、`SafetyGate`、机器人代码、对端、策略、熔断与租约。UI 心跳只能由 UI 线程产生。未就绪、状态缺失、解析失败和旧监听器回调均不能使能。
3. 纯收紧、暂停、切断、操作员接管、本地或远端急停、断联、生命周期监视丢失、看门狗、锁屏、切用户、熄屏、睡眠、关窗、退出及租约终止都落到同一停机链。锁内先使能位置零，撤销虚拟输入、租约、待批及已签未用令牌，使旧代次的写入无效，并停止可再次使能的计时器。解锁后同步向已连接目标补发三帧失能，禁止在补帧窗口重新使能。断链时只落本机状态，不向搜索候选补发。传输已停止或丢包时，不能声称机器人已收到帧。
4. 桥锁只保护状态，依次进入仲裁、策略和租约的短临界区。不得持桥锁等待控制队列、IPC、文件或 NT4。DSClient 事件已在控制队列时直接补帧，其他线程在桥锁外同步等待，防止退出先于补帧（#259）。每帧只在副本中叠加虚拟输入，停机后恢复六槽中性数据或实体输入。实体轴、按钮或 POV 介入优先，解除介入不恢复原租约。
5. 暂停保留策略和只读连接，恢复不重放命令。切断同时撤销策略、关闭监听和既有流。关窗、退出同样切断。断线重连、看门狗恢复或系统唤醒均不自动使能。所有操作保持原急停锁存，复位仍走应用既有人工流程。
6. NT4 等待连接、读值与发送均在桥锁外。写入绑定会话及撤权代次，发送前再次检查。已经提交给操作系统的字节无法撤回。安全事件异步进入审计，文件系统阻塞不能拖住控制环。审计写入失败切断对应监听器。

## 3. Ask-Before-Act

| 当前状态 | 条件 | 结果 |
| --- | --- | --- |
| 新请求 | 会话、目标、方法、策略、参数及安全门合格 | 进入待审批，同一 IPC 调用保留并等待 |
| 待审批 | 人工批准且当前门禁仍有效 | 生成仅供原调用领取的随机短令牌 |
| 待审批 | 人工拒绝、超时或会话终止 | 移除，不产生令牌 |
| 已签发 | 首次领取，绑定逐字节一致且仍在期限内 | 消费，重核当前权限与门禁，仅执行一次 |
| 已签发 | 绑定不符、重复领取或超时 | 令牌失效，拒绝执行 |
| 任意非终态 | 停机、切断、策略变更或代次失效 | 作废，不重新入队 |

队列最多 16 条，含已签未用项。每个绑定至多 16 KiB，满时拒绝新项，保留在先请求。会话最多 4 条。标识符使用 16 个随机字节，令牌使用 32 个随机字节。单调时钟下待批上限 30 秒，签发后上限 2 秒且不跨原期限，到达边界即失效。随机源不可用或时间异常关闭本次授权。令牌只在内存中流转，禁止放进 IPC、监控或审计。

绑定包含会话、方法、目标、完整参数和当前租约编号。参数以有类型的排序 JSON 比较，整数与小数分开，拒绝重复键、未知字段及伪造的批准参数。等待时不占桥锁，客户端断开或插队会结束该请求。桌面 `askBeforeAct` 对 `mode.set`、`enable`、`input.set` 和 `nt.set` 逐次确认。`simOnly` 也遵守 `requirePerEnableApproval`。仅持有者可续约且不能延长单次硬截止时间。审批等待不代续租，手柄输入独立在 0.5 秒到期。

## 4. 宿主接口

C 字符串均为 NUL 结尾 UTF-8。句柄由宿主独占生命周期，释放前停止派发并等待在途调用归还。返回的 JSON 字符串由调用方恰好释放一次。

| C ABI | 用途 |
| --- | --- |
| `ds_core_new()`、`ds_core_free(core)` | 创建和释放共用句柄，释放前执行退出失能 |
| `ds_core_ai_call(core, operation, arguments_json)` | 唯一新增函数，入参为下表操作名和 JSON 对象，返回拥有所有权的 `char *` |
| `ds_core_free_string(s)` | 释放返回值 |
| `ds_core_set_global_stop_state`、`ds_core_set_lifecycle_monitor`、`ds_core_lifecycle_disable`、`ds_core_heartbeat` | 沿用真实宿主信号，不能由 AI 代报 |

Tauri 只注册固定命令，用运行时注入的主窗口及其本地应用来源校验调用者。拒绝远程内容、开发服务器和其他窗口。没有通用的前端操作名透传。Rust 只做来源检查、类型转换、句柄管理与 JSON 转发。所有字段区分大小写。

| Tauri 命令 | 前端 JSON 入参 | C 操作名 | 成功 data |
| --- | --- | --- | --- |
| `ai_snapshot` | `{}` | `snapshot` | 监控快照 |
| `ai_policy_update` | `{"policy":{"level":"simOnly","guardrails":{"maxStickMagnitude":0.25}}}` | `policy_update`，仅传内层 policy | 快照 |
| `ai_listen` | `{}` | `listen` | 快照 |
| `ai_decide` | `{"requestId":"…","approve":true}`，拒绝传 false | `decide` | 快照，绝不返回令牌 |
| `ai_pause`、`ai_resume`、`ai_cutoff` | `{}` | `pause`、`resume`、`cutoff` | 快照 |
| `ai_audit_page` | `{"before":101,"limit":50}`，两项可省 | `audit_page` | `{records,nextBefore}` |
| `ai_audit_export` | 同上 | `audit_export` | `{jsonl,nextBefore}` |
| `ai_cli_health`、`ai_cli_install`、`ai_cli_uninstall` | `{}` | `cli_health`、`cli_install`、`cli_uninstall` | CLI 健康报告 |

返回 `{"ok":true,"data":…}` 或 `{"ok":false,"error":{"code":"DENIED_BY_POLICY","reason":"policy_relaxation_requires_disabled"}}`。错误码沿用 ADR-0022，包括 `INVALID_ARGUMENT`、`BLOCKED_BY_SAFETY_GATE`、`REJECTED_BY_APPROVAL` 和 `UNAVAILABLE`。无句柄或分配失败返回空指针，Rust 按不可用处理。Tauri 参数反序列化失败直接拒绝调用。未知错误、空结果、旧快照均不能视为批准或就绪。

策略是一次完整替换。必填 `level`，省略的护栏取该档位预设。修改单项时应提交当前整份 `guardrails`，禁止把只读摘要一起回传。运行期间降到标准只读档可直接发 `{"level":"readOnly"}`。即便处于只读档，调高自定义限幅也要等到失能且没有活跃控制。

布尔项为 `allowRealRobot`、`allowVirtualInput`、`allowNT4Write`、`requirePerEnableApproval`、`allowRestartRobotCode`、`allowRebootRoboRIO`。数值项为 `maxEnableDurationSeconds`、`leaseIntervalSeconds`、`maxStickMagnitude` 和 `idleRevokeSeconds`。数组为 `allowedModes` 和 `nt4WritePrefixAllowlist`。类型、范围、模式和前缀采用 DSCore 同一份策略校验。

## 5. 快照、历史与审计

| 字段 | 内容 |
| --- | --- |
| `policy`、`paused`、`listening` | 配置档位和护栏、暂停状态、实际监听状态 |
| `sessions[]`、`owner`、`target`、`lastCommand`、`lastStop` | 已认证会话的 id 与不可信客户端名、租约持有人、应答对端、最近命令和停机原因，无值为 null |
| `lease` | 配置与生效档位、闲置降级、熔断计数，可选 activeLease、leaseSecondsRemaining、hardStopSecondsRemaining、idleSecondsRemaining、breakerCoolingSecondsRemaining。缺少倒计时表示该计时器未启用 |
| `safety` | enabled、connected、mode、estop、remoteEstop、watchdogHealthy、globalStopReady、monitored、loopback、paused 及租约和虚拟输入 |
| `pending[]` | id、request、secondsRemaining、untrusted。request 含 session、method、target、params、leaseId |
| `arbitration`、`virtualInput` | physical / virtual / neutral，当前 neutral 和 activeSlots。各槽含 slot、axes、buttons（十六进制字符串）与 povs |
| `inputHistory[]` | id、slot、session、requested 原值、applied 限幅值、sent 成功发送的首帧按 NI 解码后的值。未观测到发送为 null，不代表机器人确认 |
| `ntWrites[]` | session、不可信 topic、before、after、untrusted。优先使用已订阅的前值，无观测时回退到本连接上次写入值，仍未知则为 null。after 为已发送的带类型值，不保证机器人采纳 |

两类历史各保留最近 32 条，按旧到新排列。日志由 `AIAuditLog` 轮转，按追加序号降序分页，系统校时不改变分页顺序。`before` 是排他正整数游标，`limit` 为 1 到 100，默认 50。`nextBefore=null` 表示已到末页。导出同一页的 JSONL，每条一行，由桌面保存对话框决定目的文件。命令不接收文件路径，不导出会话凭据。页面须将日志、远端数据和审批参数作为不可信数据处理。

## 6. CLI 安装与健康检查

安装只在用户主目录的 `.local/bin` 内创建指向当前宿主同目录 `MatchSticksDriverStaionCLI` 的 `msds-ai-cli` 符号链接，Windows 两个文件名均加 `.exe`。目标和文件名由宿主确定。禁止用户传路径、提权、执行安装命令、修改启动脚本、注册表或全局 PATH。目录未在搜索路径中时如实报告。实际随包分发和界面提示由后续阶段负责。

macOS/Linux 逐级使用目录句柄、不跟随链接，检查当前用户所有权和组及其他用户不可写，只创建缺失目录，不覆盖文件。Windows 检查目录和源文件的重解析点，系统不允许当前用户建链接时拒绝。三端卸载均要求旧链接的目标准确匹配。普通文件、未知链接和不安全目录保留原状。健康检查不执行 PATH 内的程序。

报告字段 `binaryAvailable`、`installed`、`onPath`、`shadowed`、`healthy` 表示随包文件、受管链接、搜索路径与遮蔽情况。`listening`、`tokenReady`、`authenticatedSessions` 独立说明监听、受保护凭据一致性和当前连接数。健康报告不授予控制权。

## 7. 验证范围

Swift 回归覆盖令牌、IPC、门禁、并发等待、真实回环仿真收帧、NT4、断联、失能、审计和隔离文件系统。Rust 核对 Tauri 命令元数据和跨 ABI 行为。新增接口不构成 SwiftUI 或 Tauri 监控页交付，也不构成真实桌面、台架或真机验收。
