# 真机台架手册（照单跑）

> 2026-10-01 整理自 `docs/protocol/ds-protocol-2026.md` 三节待实测清单。
> 真机到手后逐项执行：每项先跑「操作」，再回写协议档案（已核查/差异）与本手册勾选。
> 台架纪律：**不能让电机动**——首次联调以失能态抓包/对灯为主；使能验证前确认
> 机器人架空、急停在手。
>
> **计数口径**：本手册 2B/2C/2D 等历史章节里的检查数是各自执行当日的快照（如 382/92、
> 376/92、488/129），**不是当前结果**。2026-11-22 更名分支曾记录 DSCoreTests 852/0、
> UI 321/0；随后迁移测试继续扩充，计数已变化。当前门禁以 `swift run DSCoreTests` 与
> `scripts/test-ui.sh` 的 0 failures 为准，不绑定固定检查数。

## 0. 台架准备

> 2026-11-23 二级更名、2026-11-24 无空格拼写修正：应用为 `MatchSticks Driver Station`，模拟器可执行为 `MatchSticksDriverStaionSim`；环境变量用 `MATCHSTICKS_DRIVER_STAION_*`（旧 `MATCHSTICKS_DRIVER_STATION_*`、`MATCHSTICKS_DS_*` 与更旧 `GHDS_*` 仍按序回退读取）；数据目录为 `~/Library/Application Support/MatchSticksDriverStaion`（旧 `MatchSticksDriverStation`、`MatchSticksDS` 与 `GHDriverStation` 链式保留，不删除）。

- [ ] DS 装「仍要打开」流程走通（首次）；本地网络授权「允许」已点
- [x] `bash scripts/test-e2e.sh` 本机全绿（打包版基线）
- [ ] 抓包开启：Settings 页抓包录制（.dsrec）全程留存；镜像 lsusb/系统报告
- [x] MatchSticksDriverStaionSim 回归先跑一遍作对照（`swift run DSCoreTests` 全绿基线）

## 1. MRC / SystemCore（真机抓包比对）

- [ ] **协议总比对**：真机 SystemCore 抓包 vs 逆向文档语义（现行依据 = 逆向文档 + robot_sim）；
      差异逐字段回写协议档案
- [ ] **/Dscomm/* 机器人侧回写键位**：OpModeSelection 等（NT4 6767 通道已联测，
      键位以真机为准）
- [ ] **console/error TCP tag id**（0x0B–0x19 范围内确定具体值）
- [ ] **摄像头流协议**：现仅 MOCK 通道（MatchSticksDriverStaionSim :6769 HTTP JPEG）；抓真机流，
      定协议（容器/端口/限流语义），按实物替换 DS 侧数据源（UI 槽位与限流保留）
- [ ] **0x2E → 物理手柄震动**：协议侧已核查（编码金样本 + 端到端同值）；真机发
      不同 rumble 值观察手柄震动强度/通道对应（L/R/双扳机），必要时调整映射
- [ ] NT4 权威性确认：NT4 ControlData 与 UDP V2 的优先级/并存行为（断其一观察）

## 2. NI（roboRIO 1.0 / 2.0 真机核对）

- [ ] 控制包/应答包逐字节抓包比对（2025/2026 协议年份变体是否存在字段漂移）
- [ ] 0x0C 手柄 tag：多手柄时「每手柄一 tag」还是单 tag 多条目
- [ ] 0x0F/0x10 首连触发：requestDate=1 的确切时机与 DS 重发策略
- [ ] TCP keepalive 频率与描述符重发时序
- [ ] CPU tag 核数 float 实际值；PDP 0x08 布局（当前跳过）
- [ ] roboRIO 1.0 与 2.0 同实现行为一致性（同一 DS 分别连两代核对）
- [ ] （后续）FMS 1115 路径——季外赛 Cheesy Arena 扩展时核对

## 2A. Radio / 连接状态专项（2026-10-31）

> 本节勾选只表示测试已经执行，结果以每项标注为准；实际队号不写入本文件。

- [x] **自动模式 radio 在线判定：不通过**。OM5P 可 ping 通但拒绝 TCP 80，诊断页显示未响应；
      自动探测地址经 `lsof` 核对确为 radio:80，属于假阴性
- [x] **手动 roboRIO IP 目标选择：不通过**。填入 roboRIO 地址后 radio 灯变为已响应，
      独立探测证明该绿色来自 roboRIO:80 而非 OM5P
- [x] **radio → roboRIO 拔线：不通过**。拔线窗口内 Mac 与 OM5P 始终在线，roboRIO TCP 80
      断开 26.466 秒，`.wpilog` 的 radio 却全程为 true，整段断线漏报
- [x] **Mac 有线断线检测：不通过**。实际断线后约 75.655 秒 radio 才变 false；
      阻塞式 TCP connect 导致探测队列无法按配置超时更新
- [x] **错误队号目标切换：通过**。探测切换到相邻错误网段，最终显示未响应；
      旧绿色滞留问题归入上一项，不计为及时翻转
- [x] **机器人通信建立与恢复：不通过**。完整真机抓包 1534.505 秒内 43180 个控制包发出、
      0 个应答；roboRIO TCP 1740 拒绝连接，不能宣称通信或恢复已验证
- [x] **10 分钟进程与有线链路稳定性：通过（仅限此项）**。110 个样本覆盖约 10 分钟，
      进程存活、en4 与两端 ping 全程在线；机器人通信始终未建立，不据此判全功能通过
- [x] **正常退出与重开：通过（设置持久化）**。Cmd+Q 后重开保留正确队号与空手动 IP，
      生成新会话日志；radio 假阴性与通信未建立仍然存在
- [x] **UI / 控制环稳定性：不通过**。会话 4 退出前最终有 3573 条 UI stall、3 次看门狗触发；
      另一段完整抓包中控制环速率最低约 6 Hz，需单独定位
- [ ] Wi-Fi 断线与恢复（本次使用有线连接，未验证）

## 2B. 2026-11-14 修复后验收（全部待真机——以下每项均未执行，禁止预勾选）

> 2026-11-14 在 `fix/om5p-teleop-readiness` 工作树修复 2A 节确立的缺陷（radio 探测阻塞与
> 选址、`.local` 空发窗、坏包静默、0x0C 按钮字节、UI stall / 控制环性能共十项），本机测试
> 全绿；2A 的失败记录原样保留。本节为修复后的真机复验单：**勾选 = 已执行且达到「期望」**，
> 修复只过了本机测试，未过真机前任何一项保持空白。本文件为对外文档，地址一律用 `10.T.E.x`
> 占位（T=队号÷100、E=队号÷100 余数；radio=`10.T.E.1`、roboRIO=`10.T.E.2`），实际值只记
> 私有工程日志。修复明细与测试证据：`engineering-log/attachments/om5p-readiness/`（私有）。

### 2B-0. 前置基线（本机完成，不占真机时间；任一失败不进入真机联调）

- [ ] `swift run DSCoreTests` 与 `scripts/test-ui.sh` 均以 0 failures 为准（2026-11-14 历史基线
      为 382/92，**非当前计数**；台架当日重跑一遍确认工作树未漂移，以实际输出为准）
- [ ] `scripts/test-e2e.sh`（打包版判活：进程存活 + 控制环吞吐 ≥40Hz + WebUI connected）——
      2026-11-14 本工作树已通过，吞吐汇总行最低 49.9Hz；台架当日重跑确认工作树未漂移
- [ ] `scripts/test-update.sh`（Sparkle 升级链路 + 更新安全门双阻断）——
      2026-11-14 本工作树 Leg A（9.9.8→9.9.9）与 Leg B（通信活跃阻断 + 强退不自动重启）均通过

### 2B-1. macOS 本地网络权限（连接失败第一嫌疑）

- [ ] 打包版首次启动出现本地网络弹窗并点「允许」；系统设置 → 隐私与安全性 → 本地网络中
      MatchSticks Driver Station 处于开启；PermissionsView 自检页复核
- [ ] 权限页徽章只在本次启动内变绿：本地网络需要真实机器人连接或非回环 NI 服务发现，
      防火墙需要同一网络的另一台设备访问页面给出的验证地址；每次重新启动应用都回到
      橙色「未验证」并重新检测（橙色 = 尚无证据，红色 = 系统明确拒绝，灰色 = AUTO_SIM 跳过）
- [ ] 权限专项一律用 Finder/`open` 启动 GUI：Terminal 直执行 .app 内二进制属 CLI 启动、
      权限豁免/归属改变，「命令行能通、GUI 连不上」属预期差异，不得据此误判协议问题

### 2B-2. tcpdump 与 roboRIO 端口监听判别（外部取证，与 DS 日志互证）

- [ ] tcpdump 全程开着再启 DS（需 sudo/BPF 权限——2026-10-31 因无 BPF 未用，本次提前授权；
      网口以 `ifconfig` 实测为准，10-31 为 en4）：
      `sudo tcpdump -i enX -w evidence.pcap 'udp port 1110 or udp port 1150 or port 1740 or port 80 or udp port 5353'`
- [ ] roboRIO 端口判别（判别表：ping 通 ≠ 服务在；:80 是设备配置页 ≠ DS 通信）：
      `nc -vz 10.T.E.2 80`（配置页，通也只证主机活）、`nc -vz 10.T.E.2 1740`（NI 慢速通道，
      refused = 机器人侧服务未监听）、`ssh admin@10.T.E.2 'ss -tuln'` 核对 UDP 1110 / TCP 1740
      监听（roboRIO 账号/命令以实际镜像为准，待实测）；DS 侧 `lsof -nP -iTCP:80 -iTCP:1740`
      核对探测/建链目标

### 2B-3. 自动/手动 radio 目标区分（假绿/假阴性修复的实物确认）

- [ ] 自动模式 + 队号已设：radio 探测目标恒为 `10.T.E.1:80`，与手动 IP 无关（lsof 核对）；
      OM5P 在线但 :80 拒绝（RST/refused）时机器人页显示「已响应」——10-31 假阴性场景复测
- [ ] 手动 IP 填 roboRIO `10.T.E.2` 并应用：radio 灯**不得**变绿（10-31 假绿场景复测）；
      手动 IP 只改变 roboRIO 通信目标，不参与 radio 选址
- [ ] 队号改为错误相邻网段：探测目标随切换、最终未响应；改回后恢复。注意：新 UI 中
      输入队号并应用会清空手动地址；若要验证“保留手动 IP 时改队号仍影响 Radio”，
      须先改队号并应用，再重新输入手动 roboRIO 地址 `10.T.E.2` 并应用
- [ ] 队号 0：不探测；AUTO_SIM：目标 `127.0.0.1:8080`

### 2B-4. 拔线矩阵（期望；每项先失能态、抓包开着）

- [ ] **Mac↔radio 拔线**（拔 USB 网卡/网线）：radio 灯数秒内转灰（探测周期 2s + 0.6s 有界
      截止，预期 ≤ ~5s，实测记录具体值；10-31 为 ~75.7s 滞后——不得复现）；插回后 1–2 个
      探测周期恢复「已响应」；窗口内 tcpdump 持续可见 1110 出包（控制环不停发）
- [ ] **radio↔roboRIO 拔线**：radio 灯保持「已响应」（radio 本身在线，正确行为，非漏报）；
      `nc -vz 10.T.E.2 80` 在窗口内不可达；若通信已建立 → 机器人通信断开、看门狗自动失能
      （`.wpilog` `/DS/Enabled` → false）；若 0 应答未解决 → 本项只验 radio 灯不误灰 +
      roboRIO:80 独立探测翻灰，并如实记录「通信断开翻转未验」
- [ ] Wi-Fi 断复仍按 2A 末项欠账处理，本轮有线为主

### 2B-5. 零应答判别：协议漂移 vs 机器人静默（原始异常收包日志）

- [ ] 现象复现（.dsrec：controlOut 持续、responseIn=0）时，先读持久化事件日志（应用内
      事件列表只留 1000 行滑窗，须用 `open --env MATCHSTICKS_DRIVER_STAION_LOG_FILE=…` 启动留档）：
      出现「无法解码应答（来自 10.T.E.2，n 字节，前缀 …）——已丢弃，不建立连接」=
      **有包但解码失败 → 协议漂移嫌疑**：留存日志 + pcap + 首包 hex，差异回写协议档案，
      改解码逻辑必须走 feat/fix 分支 + 金样本回归，不当场改判
- [ ] 日志无该行 + tcpdump 显示 1150 方向无包 = **机器人静默/服务侧**：按 2B-2 核对
      roboRIO 1740/1110 监听与镜像状态，不归因 DS 协议
- [ ] 两种结论都必须同时有 .dsrec + pcap + 控制台日志三方证据才可下

### 2B-6. 50Hz / UI stall / 看门狗（10 分钟稳定窗）

- [ ] 「控制环吞吐：… Hz」汇总行全程 ≥40Hz（E2E 同门限；协议名义 50Hz），无 10-31 的
      33→6Hz 塌陷趋势；按分钟重算 .dsrec 复核（方法同 10-31）
- [ ] UI stall 行（>100ms 探针）从 10-31 的数千条/10 分钟降至个位或零；>200ms 看门狗
      触发 0 次；仍密集 → 带 `MATCHSTICKS_DRIVER_STAION_LOG_STDERR=1` 复测定位，不勾选
- [ ] 看门狗若触发：必须伴随自动失能 + 事件日志「看门狗触发…」留痕，恢复后不自动重新
      使能（需人工）

### 2B-7. 失能先行与架空急停（贯穿 2B 全节的红线）

- [ ] 全程自失能态开始（`/DS/Enabled` 全程 false 直到最后使能专项）；驱动轮架空离地、
      物理急停在手；首次联调不按任何使能键；拔线/强杀类测试只在失能窗口执行

### 2B-8. Teleop Enable / Disable / E-Stop

先隔离电机输出，在已安装的应用中完成以下检查。系统权限由操作员确认。

- [ ] 未授予输入监控时，真实连接的 Enable 和 Practice 均被拒绝。手动连本机模拟器也须获得授权。
- [ ] 在「权限与帮助」请求输入监控，进入系统设置勾选应用。回到应用重新检测，必要时重启，确认监听器变绿。
- [ ] 输出隔离后使能，切到 AdvantageScope 或编辑器，按空格。确认只有一次急停记录、控制包急停位置位。复位后保持失能。
- [ ] 分别在后台和正在编辑队号的输入框内按主回车、小键盘回车，确认立即失能，半截队号没有提交。
- [ ] 在 Practice 倒计时重复停机测试，等过下一阶段边界，确认没有自行使能。失能且未练习时，在其他应用打字不触发急停。
- [ ] 在输出隔离时切入受保护的密码框，检查失能记录。离开密码框并重新检测后，应保持失能。
- [ ] 撤销输入监控或令监听器无法恢复，核对失能日志、权限徽章和再次使能的拒绝原因。重新授权后仍须手动使能。

1. 前置回读：架空✓ 急停在手✓ 失能态✓ 通信 connected✓ 事件日志无看门狗触发✓ 电量正常✓
2. 模式选 Teleop（非 Test/Auto，控制字 bit0/bit1 不误置）；.dsrec/.wpilog 已在录
3. 失能态先演练急停：Space 触发 → estopEngaged 锁存、使能冻结 → Esc+I 复位成功后才继续
4. 首次使能：按住 `[` 与 `]` 再按 `\`（或操作页按钮，仅 `canEnable` 满足时可点）→ 架空
   空转数秒即止 → Enter 失能；期间全程手不离物理急停
5. Disable 验证：Enter → `/DS/Enabled` 立即 false，电机停
6. E-Stop 使能态演练一次：Space → 控制字 bit7 置位、输出冻结；Esc+I 复位后不得自行恢复
   使能，需重新 Enable
7. 顺手核对 Backspace=A-Stop、F1=重扫（非门禁，异常才记缺陷）

### 2B-9. 证据归档（每会话；公开文档只引用脱敏名）

- [ ] `.dsrec`（Settings 页抓包全程开，captures/ 目录）、`.wpilog`/`.dslog`
      （`~/Library/Application Support/MatchSticksDriverStaion/Logs/`）
- [ ] `MATCHSTICKS_DRIVER_STAION_LOG_FILE` 控制台日志（含坏包/UI stall/吞吐/看门狗行）+ 截图（机器人/权限页）
- [ ] tcpdump pcap + 2B-2 判别命令的终端输出（nc/lsof/roboRIO 侧 ss）+ 如复用 10-31 的
      JSONL 监测则一并；全部收入当日证据目录（持久路径，勿只放 /tmp），工程日志记路径

### 2B-10. 停止 / 回退规则

- [ ] **红色信号立即停**：Space E-Stop + Enter Disable 双保险，必要时拔网线——适用于电机
      意外动作、使能态下断链而未失能、E-Stop 无效、看门狗触发后输出未冻结
- [ ] 安全类失败（急停/看门狗/失能方向任一不符预期）→ 当日台架终止，不换参数重试；证据
      收齐后走修复流程，修复必须先过本机安全链测试（DSCoreTests + UI + E2E，均 0 failures；
      2026-11-14 历史基线 376/92，非当前计数）再约下次
- [ ] 非安全失败（radio 灯时延、UI stall、吞吐塌陷）→ 允许继续失能态抓包取证，但冻结
      一切使能类项目（2B-8 不执行）
- [ ] 归因二分：真机疑似回归时退回 stable（v0.1.0-alpha.7 基线）同场景重测对照；未过
      安全链的实验构建不上台架

## 2C. 2026-11-14 真机实测结果（roboRIO 2.0 + OM5P，全程先失能）

> 本节记录已执行项目的实际结果，不把 2B 的待验项全部视为已通过。测试中使用真机队号配置，公开文档仍不记录该值。

- [x] **Radio 自动模式在线判定：通过**。OM5P 可 ping 通但拒绝 TCP 80（RST），诊断页正确显示「已响应」。
- [x] **Radio 目标与 roboRIO manualIP 解耦：通过**。Radio 始终按队号派生 .1 探测，roboRIO 手动地址只影响机器人通信。
- [x] **NI 建链：通过**。`commState=connected(roboRIO)`，程序已检测到、电池约 12.65V、丢包 0%；UDP 真机应答证明必须 bind 1150，已修复。
- [x] **Teleop Enable / Disable：通过**。日志依次记录 `ENABLED（Teleoperated）` 与 `Disabled`，无自动重新使能。
- [x] **E-Stop 锁存与复位：通过**。Space 后显示急停锁存并使能不可用；复位后解除锁存且保持失能。
- [x] **控制环：通过**。真机吞吐约 50Hz、当前丢包 0%；无旧 33Hz 轮换天花板。
- [x] **队号切换：通过**。切到 8810 后目标立即改为 `10.88.10.x` 并回搜索态，不保留旧 11019 连接；切回后可恢复连接。
- [x] **本机与打包回归：通过**。DSCoreTests 386/0、UI 92/0（2026-11-14 当时计数，非当前结果）、打包 E2E（最低 49.9Hz）与 Sparkle Leg A/B。
- [ ] **物理手柄轴/按键/POV：未验证**（本次无手柄接入，不能据此宣称可实际驾驶）。
- [ ] **Wi-Fi 断线与恢复：未验证**（本轮使用有线连接）。
- [ ] **pcap 抓包：未获取**（本机 BPF 权限拒绝；已用 UDP 1150 实际监听证明真机应答目标端口）。
- [ ] **roboRIO SSH 端口监听：未核对**（主机密钥发生变化，按安全提示停止，未绕过验证）。
- [ ] **电机实际运动：未验证**（未接手柄，只验证了控制包与使能/急停链路，未让机器人运动）。
- [x] **Mac↔Radio 拔线时延：通过**。失能态拔线后机器人通信 <1s 回搜索态（看门狗链路判定），Radio 指示约 2s 翻为无响应（.wpilog 毫秒时间戳实测）；旧版同场景 Radio 灯 ~75.7s 才翻。插回恢复时间待复测（见下）。
- [x] **F310 接入即崩溃缺陷：已修复并回归**。D 档（DirectInput）接入触发 `IOHIDDeviceGetValue` IUO-inout 强解包 Trap（真实设备路径首次执行即炸）；修复后带手柄启动稳定，DSCoreTests 386/0 + UI 92/0（当时计数，非当前结果）。F310 D 档（046D:C216）继续走 IOHIDManager；X 档（046D:C21D）已实现应用内 IOUSBHost reader，尚待实物验收，不以系统未绑定 XInput 驱动为由放弃支持。
- [ ] **台架前置检查（新增）：确认 roboRIO 手动 IP 为空**。残留 manualIP（如 127.0.0.1）会使应答过滤静默拒绝一切真实机器人应答——症状：Radio 绿、ping 通、1740 开，但 commState 永远 searching 且零日志。UI 测试曾污染共享设置；非 USB 真机实测前，在连接页唯一的“队伍号或 IP 地址”输入框中输入真实队号并应用即可清除残留手动 IP——**不要填 `0`**（`0` 仅适用于 USB-only 验证）。应用后输入框应显示该队号、手动地址警告消失；如需直接核对，看 WebUI 的 `manualIP` 为空。
- [ ] **Radio 反复上下电后可能系统挂死**（L1 链路活、ARP 全 incomplete）：症状为整网失联但网口灯正常；处置 = Radio 断电 10s 重开。Radio 断电回网后机器人可能停止回应 UDP 探测（本日实测：DS 50Hz 发包正常、机器人零回包），根因未查（机器人在场时 SSH 上去看 DS 服务状态/重启 robot code）。
- [x] **F310 槽位显示与实时值：通过**。操作员在安装版（0.1.0-alpha.9）确认 UI 显示设备并随摇杆/按键实时更新；枚举探针证实 1 设备、4 轴/12 钮/1 帽（D 档，识别名 Logitech Dual Action）。

## 2D. 2026-11-21 无 Radio 台前预备（仅本机证据）

> 本节只记录无硬件预备，不把 2B/2C 中未完成的真机项视为通过。

- [x] **模拟/测试会话设置隔离：通过**。AUTO_SIM 不再持久化回环 manualIP；UI、打包与升级测试使用独立 UserDefaults suite。打包 E2E 前后比较正式域 manualIP 与队号，实际值不输出，二者均未变化。
- [x] **已应用手动地址警告与断复证据：通过本机回归**。普通手动地址提示自动发现关闭；127/8 回环地址在已设队号时明确提示指向本机。Radio 与本机网络状态翻转写毫秒级事件日志，重复状态不刷屏。
- [x] **本机基线：通过**。DSCoreTests 488/0、UI 129/0（2026-11-21 当时基线，**非当前计数**）；打包 E2E 最低 50.0Hz，覆盖 WebUI connected、模拟 Radio 已响应、日志落盘与正式设置未变；Sparkle Leg A/B 通过。
- [x] **最终预备包与 GUI 干跑：通过**。`0.1.0-beta.20261121.radio-preflight` 为 universal 构建，deep/strict 签名及 DMG SHA256 校验通过；经 `open` 启动后核对版本、失能/未急停、WebUI、空 manualIP 与网络事件日志。
- [ ] **pcap 权限：仍阻塞**。`tcpdump -D` 可列接口，但实际 loopback 抓包被 `/dev/bpf0` Permission denied 拒绝；真机前须按 2B-2 用授权后的 `sudo tcpdump` 先验证写包，不得绕过系统权限。

本轮真机结果见 2E；Wi-Fi 与 pcap 仍未完成。

## 2E. 2026-11-21 OM5P 真机复验（有线，全程失能）

> 实际拓扑：Mac 有线网卡 → Radio → Radio Power Module → roboRIO；VRM 给 Radio Power Module 供电。以下勾选表示已执行，结果以每项标注为准；全程未 Enable、未让电机运动。

- [x] **初始识别失败定位：Radio DHCP 无服务**。有线网卡为 169.254 自分配地址，DHCP `INIT / no server`，到 Radio/roboRIO 的流量错误地走 Wi-Fi 默认路由。Radio 重启后获得有效 10.T.E.x 地址，路由回到有线网卡。
- [x] **重启后基线：通过**。Radio ping 约 0.8ms、:80 RST 正确判在线，roboRIO 建链、TCP 1740 打开，初始控制环约 50Hz、丢包 0%，全程失能。
- [x] **Mac↔Radio 断开：通过**。物理链路 inactive，机器人通信回 searching，1.25 秒静默后自动失能；Radio 事件与 WPILog 均转为无响应/false。
- [x] **Mac↔Radio 普通插回自动恢复：不通过**。物理 link up 后超过 50 秒仍 `DHCP INIT / no server`，回到 169.254，自 Radio 和机器人通信均未恢复；不是 DS 协议解码失败。
- [x] **Radio 断电重启恢复：最终通过，但有抖动**。首次建链和 Radio 响应后又短暂断开，随后自动恢复；最终 30 个状态采样全 connected，Radio 10 次 ping 0% 丢包。
- [x] **roboRIO→Radio Power Module 断开：通过**。Mac 链路和地址不变，Radio 保持在线；roboRIO 不可达，DS searching 并自动失能。
- [x] **roboRIO→Radio Power Module 恢复：重插紧后通过**。首次插回 ARP incomplete，重新插紧且链路灯正常后 ARP/ping 恢复，DS 自动重新建链；期间 Radio 有短暂响应翻转，已留日志。
- [x] **UI / 控制环性能：不通过**。事件日志共 6,997 条 UI stall；187 条吞吐样本最低 5.0Hz，中段存在持续塌陷，虽最后恢复约 50Hz 仍不得判性能通过。禁止据此构建进行使能类验收。
- [ ] **Wi-Fi 断复与 pcap：未执行**。本轮使用有线；BPF 权限仍未解决，不能宣称有 pcap 证据。

## 2F. 2026-11-21 后续有线诊断（全程失能）

- [x] **静态 IP 二分：通过，指向 DHCP 路径**。原网卡临时改为 10.T.E.50/24 后 Radio/roboRIO 立即可达并建链；静态 IP 下拔出 Mac↔Radio，11:02:56 自动失能，11:02:59 Radio 恢复，11:03:03 roboRIO 重新建链。pcap 显示 UDP 1110/1150 应答中断后恢复，静态窗口不依赖 DHCP 新租约。测试后两个网卡服务均恢复 DHCP。
- [x] **pcap：已获取并验证可读**。基线快照有 6,701 个控制出包和 6,701 个应答入包；静态拔插窗口可见单向发包、应答恢复与重新建链。后续更换为不同 MAC 的 USB 网卡后 en7 消失、新 en8 即使同静态地址也不可达，该段不用于反证原结论。
- [x] **10 分钟稳定性：通信无断链，性能不通过**。600 秒窗口未捕获 commState 断开，但仅 569 次状态采样；161 条 UI stall，139 条吞吐样本最低 13.6Hz、最后恢复 50Hz。期间有一次 DSCoreTests 干扰与负载峰值，不能据此宣称纯 DS 单因素结论，也不能判性能通过。
- [x] **连接态更新安全门：通过**。失能但 roboRIO 通信活跃时 `updateGateAllowed=false`，原因明确为通信活跃。
- [ ] **遥测细节：未闭环**。Loss=0、Radio=true、Enabled=false；roboRIO CPU 与 CAN 持续为 0，仍需协议/机器人侧核对。
- [ ] **roboRIO SSH：未核对**。主机密钥变化，已只读收集当前公开主机密钥指纹，未绕过验证、未执行 `ss -tuln`。

## 2G. 2026-11-21 Wi-Fi / 隔离尝试与取消项

- [x] **Radio Wi-Fi 短暂连通，但断复未执行**。`11019_Arm` 可取得有效地址并短暂建链；Mac 会自动切回原网络，且用户明确指出 Radio Wi-Fi 无互联网，要求停止。已恢复原 H3C 网络与首选列表，移除临时 Radio 首选项，不再切 Wi-Fi。
- [x] **独立 bundle ID 权限副本：已建立并验证真实通信**。使用独立签名 bundle ID 的测试副本，系统日志有 TCC 请求但无可见弹窗；Radio Wi-Fi 短暂 connected。不得据此宣称完整权限弹窗矩阵已验证。
- [x] **Radio Power Module 供电链已确认，不能带电绕过**。Mac 实际直连 Radio，Radio→RPM 除数据外还承担供电；拔掉 Radio→RPM 后 Radio/有线链路同时 inactive。已立即恢复供电，未再要求绕过。
- [x] **当前 en8 对照证据：链路 active 但零接收帧**。静态 10.T.E.50/24 下 Radio ARP incomplete、Host is down，计数器 Ipkts=0；原千兆网卡未接回，随后 Radio 离场，未形成完整的网卡/网线/端口矩阵。
- [ ] **静态 IP 重复上下电、独立电源下绕过 RPM：未执行**。无独立 Radio 电源与硬件条件，不能伪造结论。诊断副本、专用设置域均已删除，两个 USB 网卡服务均恢复 DHCP。

## 2H. Clash Verge 系统代理 / TUN 直连专项

> 全部先在失能态执行；每项记录实际网卡与日志，不把 simulator/lo0 通过当作真机通过。
> 实现应自动绑定机器人同子网物理网卡，不得依赖 Clash 私网 DIRECT 例外；测试后恢复 Clash 原始设置。
>
> 2026-11-21 本机打包版仿真：系统代理开/关 × TUN 开/关 × 规则/全局/直连共 12 组合均保持 connected、未使能；测试后 Clash 已恢复系统代理开、TUN 关、规则。此结果只证明回环回归，不勾选下方真机项。

- [ ] **系统代理 × 非 TUN**：系统代理开/关分别覆盖规则、全局、直连，机器人保持 connected，UDP 应答和 TCP 1740 正常。
- [ ] **系统代理 × TUN**：TUN 开启后，系统代理开/关分别覆盖规则、全局、直连；日志显示机器人目标绑定物理网卡而非 utun，机器人保持 connected，UDP 应答和 TCP 1740 正常。
- [ ] **Radio 与 NT4**：TUN + 全局下 Radio 探测保持真实状态；SystemCore 可用时核对 NT4 握手与 ControlData，回包不进入 utun。
- [ ] **网络变化与安全**：TUN 开关和网卡切换后自动重选；失联仍自动失能，恢复后不得自动重新使能。
- [ ] **实际驾驶安全验收**：驱动轮架空、物理急停在手后，短时 Teleop 摇杆运动、Disable、E-Stop 均正常；未满足前置条件则保持未验证。

## 2I. Cudy AC1200 / TR1200 教程配置

> 按用户提供的《Cudy路由配置》教程执行。`192.168.10.1` 只用于初次进入管理页；LAN 改为队号网段后，DS 的 Radio IP 应留空，自动探测 `10.TE.AM.1:80`。
> 管理员密码和无线密码按队号约定设置，不写入公开文档或日志。

### 接线与路由器

1. 使用 12V DC 输入、5V 2A 或以上的降压模块，将输出接到 2Pin–Type-C 转接头并给 TR1200 供电；正负极不得接反。
2. 网线连接 roboRIO 与 TR1200 的 **LAN** 口，不接 WAN 口。
3. 通电后连接机身标签上的初始 Wi-Fi，进入 `http://192.168.10.1/` 完成初始设置：
   - 管理员密码按队号约定设置（教程示例为队号重复两遍；这是管理员密码，不是 Wi-Fi 密码）；
   - 选择 **Wireless Router / 无线路由器** 模式；
   - 建议关闭自动更新，WAN mode 保持 DHCP，但 WAN 口不接线；
   - Wireless SSID 改为 `组别-队号`（教程示例 `GL2C-1023`），Wi-Fi 密码按队伍约定设置。
4. 应用后重新进入管理页，在 **System Status / LAN** 设置：
   - IP Address：`10.TE.AM.1`（教程示例队号 1023 → `10.10.23.1`）；
   - Subnet Mask：`255.255.255.0`；
   - Save & Apply，然后改用新的 LAN 地址进入管理页。

### Driver Station 与 IP/MAC binding

1. 打开 MatchSticks Driver Station，在 Connection 填写队号（教程示例 `1023`）。
2. 机器人目标保留队号，roboRIO 手动 IP 留空；`Radio IP（可选）`也留空。此时 Radio 自动探测 `10.TE.AM.1:80`，机器人自动候选包含 `10.TE.AM.2`。
3. 在 TR1200 的 **高级设置 → IP/MAC binding** 中，选择与 DS 显示的 roboRIO IP 相对应的 MAC-Address，把该设备绑定到 `10.TE.AM.2`（教程示例 `10.10.23.2`），Save & Apply。
4. 如果 DS 显示 `None found`，先按教程检查 roboRIO 固件和接线；不要用填写 `192.168.10.1` 的方式绕过队号网段配置。

### 验收

- [x] **软件回归（2026-11-29）**：队号 1023 的 Radio 目标为 `10.10.23.1:80`，机器人自动候选包含 `10.10.23.2` 和 USB 候选；Connection 教程模式保留空 Radio IP。
- [ ] **真机基线**：按上述步骤配置后，Radio 指示响应、roboRIO 建链、TCP 1740 可用；IP/MAC binding 后 roboRIO 使用 `10.TE.AM.2`。
- [ ] **重启与 DHCP**：TR1200 重启后 Mac 与 roboRIO 重新获得正确网段地址，Radio 与机器人通信自动恢复。
- [ ] **断复与安全**：分别断开 Mac↔TR1200 与 TR1200↔roboRIO；全程先失能，失联自动失能，恢复后不得自动重新使能。
- [ ] **错误配置**：若误填 `192.168.10.1`，应能通过清空 Radio IP 恢复队号自动探测，不修改 roboRIO 地址。

## 2J. 2026-12-05 用户补充实测（物理手柄 + 真实机器人）

> 本节记录用户当日补充的实机结果，不改写上述历史场次的原始状态。用户未提供手柄型号、日志或逐项操作矩阵，因此这些结果不扩展为其他 HID / 安全专项通过。

- [x] **物理手柄接入真实机器人：通过（用户实测）**。手柄连接后可与真实机器人配合使用。
- [x] **实际驾驶与电机运动：通过（用户实测）**。机器人可以开起来，用户未报告异常。
- [ ] **完整输入与安全专项：未由本次说明闭环**。手柄具体型号、逐轴/逐键/POV、Disable/E-Stop 等仍按第 3、4 节逐项验收。

## 2K. 2026-12-05 roboRIO 1.0 + OM5P-AC 失能实测

> 使用 `0.1.0-beta.20261205.rio1-om5p-ac`（基于 `1fd0bd7`）。全程未 Enable、未让电机运动；证据在 `verification-artifacts/rio1-om5p-ac-20261205/sessions/20261205-092134-56448/`。

- [x] **真机建链与 Radio：通过**。实际物理网卡为 en9，UDP 直连 roboRIO、TCP 1740 打开；Radio 与 roboRIO ping 均 3/3。Radio TCP 80 为 RST/refused，应用仍正确显示已响应。
- [x] **失能控制链：通过本次范围**。控制包 Enable/E-Stop 位与 Request 重启位全程清零，应答的机器人 Enable/E-Stop 状态未置位；291 次 WebUI 采样全部 connected、enabled=false、无急停。
- [x] **NI 应答结构：完成本轮比对**。版本均为 1，状态值与 `0x04/0x05/0x06/0x0E` 标签结构和既有 OM5P 记录一致，未发现畸形标签。CPU 实物样本证明 `0x05` = u8 核数 + 每核四个 big-endian float；首个无机器人代码包的 37.375V 不计入正常电池范围，后续约 12.54–12.59V。
- [x] **10 分钟控制环/UI 性能：不通过**。601 秒内连接未断，但 155 条吞吐样本最低 12.5Hz、最高 50.1Hz，464 条 UI stall；无看门狗触发或坏应答日志。存在并行会话与本机构建负载，不归因为纯 DS 单因素，也不判通过。
- [ ] **pcap：未执行**。本轮未使用 sudo；`.dsrec`、应用日志与网络采样已保存。
- [ ] **手柄、Enable/Disable/E-Stop、断复与电机运动：本轮未执行**。用户明确要求不得 Enable；2J 的用户实测记录不因本节扩大。

## 3. 手柄 HID → DS 报文

- [x] **PS4 DualShock 4（054C:05C4）基础实物验收：通过**。2026-11-21 使用 PS4，默认显示清晰、无底座的 PS5 DualSense 实机外观，自动识别菜单只勾自动项。用户确认面键位置正确；实际页面确认六轴顺序 X/Y/Z/Rz/Rx/Ry，L2/R2 静止均显示 0.00。
- [ ] **PS4 完整实物矩阵**：双摇杆四方向、L2/R2 全行程、全部肩键、PS/触控板、D-Pad、L3/R3 仍待逐项操作核对。扳机 0…1 连续行程已有回归，但未操作的实物全行程不得标为通过。
- [ ] **hatswitch 角度次序**：本项目按「有效位从 1 起、顺时针 0° 起」直序映射，
      与 HID Usage Tables 帽用法表次序（1=NE）不同——实物矩阵核对后才改判，
      不凭文档记忆（Attack3 的 hat / Extreme 3D Pro 的 POV）
- [ ] 各手柄 POV 上报值与 NI DS / First DS 显示一致性
- [ ] 按钮过滤约定（Button/GenericDesktop 页 ≤64）在带媒体键手柄上的按键编号连续性
- [ ] 0x0C tag 轴 usage 顺序（X,Y,Z,Rx,Ry,Rz,Slider,Dial,Wheel）与 roboRIO
      `setAxis` 索引语义对应
- [ ] **手柄造型按键号核对（2026-11-19 新增；皮肤悬停提示即显原始按键号）**：
      冰原狼轴序与普通按键已核查，其余型号继续逐款实物核对「点亮位置 = 物理按键」——不对的记下按键号改 `GamepadLayout.layout(for:)` 表
  - [x] 冰原狼 4（USB，045E:028E）：A1/B2/X3/Y4、LB5/RB6、L3/R3 7/8、Start9/Back10、Guide11；
        方向键为按钮 12上/13下/14左/15右，无 POV 时也兼容 POV 样本（2026-11-27 HID 描述符 + 用户错位矩阵）
  - [x] 冰原狼特殊键证据：XInput 的 A 键对照可捕获，底部 Turbo/Fn 与 M1/M2 均无独立 HID 输出，不能由应用映射；
        DInput 实测 Turbo=10、M1=16、M2=17，FN 无独立事件。机器人驾驶推荐 XInput，M1/M2 通过官方软件映射为已有 Xbox 按键/宏
  - [ ] F310（D 档，046D:C216）：北1/西2/南3/东4、L5/R6、LT7/RT8（数字）、Back9/Start10、
        L3/R3 11/12、右摇杆 = Z/Rz 轴
  - [ ] DualSense（054C:0CE6）：□1/✕2/○3/△4、L1 5/R1 6、L2 7/R2 8、Create9/Options10、
        L3/R3 11/12、PS13、触控板14、轴形态（右摇杆 Z/Rz？扳机 Rx/Ry？方向键 POV？）
  - [ ] Xbox Series（045E:0B12 等）：A1/B2/X3/Y4、LB5/RB6、View7/Menu8、L3/R3 9/10、
        Share11（Guide 常不暴露）、方向键形态

## 4. 台架专项（安全链）

- [ ] 使能→拔网线：robot 侧看门狗自动 disable 时延实测（预期 ~200ms 量级）
- [ ] DS 强杀（kill -9）同上对照
- [ ] 在前台输入框和其他应用分别验证全局停机键，按 2B-8 记录结果，并核对 Esc+I 复位后保持失能。
- [ ] 真机 NI roboRIO：实测 `restartCode` 能否解除 E-Stop 锁存；若不能，验证 `rebootRoboRIO` 并分别记录结果
- [ ] 应用内更新在真机连接态点击角标：安全门阻断 tooltip 呈现

## 5. 回写要求

每项完成：协议档案对应条目改「已核查」附依据（抓包文件名/日期）；本手册勾选；
涉及代码的改动照常走 feat/fix 分支 + PR；`engineering-log` 记录台架当日条目。
