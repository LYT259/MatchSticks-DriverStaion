# DS 协议档案 — NI（roboRIO 1.0/2.0）与 MRC（SystemCore）

> 依据 CLAUDE.md/AGENTS.md 红线 2：本文件建立后为本项目 DS 协议条目的权威记录。
> 只收「已核查」与「待实测」两类，修改必须附依据。
> 建档：2026-09-16（通宵研发会话 4，Phase 1 实现时核查）。

## 来源

| 来源 | 状态 | 说明 |
|---|---|---|
| [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/)（ds_to_rio / rio_to_ds） | 已核查（2026-09-15 抓取） | 本档案主依据；实现 `Sources/DSCore/NIPackets.swift` |
| MatchSticksDriverStaionSim ↔ MatchSticksDriverStaion 本机回环 + 回归测试 | 已实测（本机） | 协议两端均我方实现，互通验证通过（78 checks + 50Hz E2E） |
| 真机 roboRIO 抓包 | 已实测（NI，部分字段） | 2026-12-05 roboRIO 1.0 + OM5P-AC 失能态 `.dsrec`（51,895 应答）、2026-12-09 roboRIO 2.0 + OM5P 失能态 pcap/`.dsrec`（122,566 有效应答）与 2026-12-25 roboRIO 2.0 + OM5P pcap/`.dsrec`（67,430 主会话应答 + 17,995 预测试应答，复验 #222/#223/#224/#359/#399）；不代表所有字段与协议年份均已覆盖 |

## 已核查条目（含实现验证）

### 端口

- DS → robot 控制通道：**UDP 1110**（FMS 下 1115），每 20ms
- robot → DS 遥测：**UDP 1150**（2026-11-14 roboRIO 2.0 真机验证：应答固定发往 DS 1150；DS 本地 socket 必须 bind 1150，不能依赖内核临时端口）
- 慢速通道：**TCP 1740** 双向
- 官方白皮书旧端口 1130/1140 **过时**（沿 GHPaths 纪律记录在案）

### DS → robot 控制包（UDP）

| 偏移 | 字段 | 值/位 |
|---|---|---|
| 0–1 | Sequence Num | u16 BE 递增 |
| 2 | Comm Version | `0x01` |
| 3 | Control | bit7 E-Stop · bit3 FMS · bit2 Enabled · bit0-1 模式（0 Teleop / 1 Test / 2 Auto） |
| 4 | Request | bit3(0x08) 重启 roboRIO · bit2(0x04) 重启代码 |
| 5 | Alliance | 0–5 = R1,R2,R3,B1,B2,B3（<3 红，%3+1 站位） |
| 6+ | Tags | 见下 |

**UDP tag 框架**：`Size(u8，含 ID 字节) + ID(u8) + Data`（size = 数据长度 + 1）。

- `0x07` Countdown：float32 BE，秒
- `0x0C` Joystick（每手柄一个 tag）：轴数 u8 + 轴 i8×n（÷127 归一，饱和 ±127）+ 按键数 u8 + 位包 ⌈n/8⌉B（LSB0）+ POV 数 u8 + POV i16×n（0–360，未按 -1）。DS 恒发 6 个手柄 tag（槽 0–5）；空槽是轴数 / 按键数 / POV 数全 0 的 tag（2026-12-06，ADR-0018）
- `0x0F` Date（首连一次）：微秒 u32 + 秒/分/时(UTC)/日/月(0=Jan)/年(1900 起) 各 u8
- `0x10` Timezone（首连一次）：IANA 标识字符串

### robot → DS 应答包（UDP 1150）

| 偏移 | 字段 | 值/位 |
|---|---|---|
| 0–1 | Sequence Num | u16 BE |
| 2 | Comm Version | `0x01` |
| 3 | Status | bit7 E-Stop · bit4 Brownout · bit3 代码启动中 · bit2 Enabled · bit0-1 模式 |
| 4 | Trace | bit5 RobotCode · bit4 isRoboRIO · bit3 Test · bit2 Auto · bit1 Teleop · bit0 Disabled |
| 5–6 | Battery | u16：电压 = 高字节 + 低字节/256 |
| 7 | Request Date | 首连 `0x01` → DS 回 0x0F/0x10 |
| 8+ | Tags | 同上框架 |

- `0x01` Joystick Output（可多条 7B 记录）：outputs u32 + 左/右 rumble u16
- `0x04` Disk：已核查 4 字节 payload 为剩余空间 u32；2026-12-05 roboRIO 1.0 与 2026-12-09 roboRIO 2.0 实物均下发 8 字节 payload（roboRIO 2.0 实测以 `0x1000` 步长递减，数值量级符合 SD 卡可用字节的 u64 BE，但最终语义仍待二次核实）。解码保留标签存在事实，当前只有 4 字节布局令 `diskFreeBytesValid=true`；未知布局不发布数值，UI 显示「待复核」，FFI 不返回伪造的容量
- `0x05` CPU：**核数为 u8** + 每核 4×big-endian float32（time-critical/above/normal/low，**实机数值为 0–100 百分比刻度**）；依据 = 2026-12-05 roboRIO 1.0（`DSCoreTests rio1CPUCountAndCoreGolden`）与 2026-12-09 roboRIO 2.0（`cores=2`，单核和 ~75–96）双代实物抓包；解码、模拟器和界面均使用 0–100 刻度。界面逐核合计四档，历史图纵轴为 0–100%（#223）
- `0x06` RAM：**Block u32（两代实机均恒为 `0x00000000`）+ Free Space u32（可用内存字节数）**；依据 = `frcnetworking` 规格与 2026-12-05 roboRIO 1.0（1,038 包）及 2026-12-09 roboRIO 2.0（2,452 包）双代实物抓包；`DSCore` 暴露 `ramBlock` / `ramFreeBytes`，旧 `ramUsedBytes` / `ramTotalBytes` 仅保留原始双字段兼容映射。界面显示空闲内存，不据此推算已用或总容量（#223）
- `0x08` PDP Log / `0x09` 未知：跳过（未解析；2026-12-09 roboRIO 2.0 全程未观察到 `0x08`）
- `0x0E` CAN：利用率 f32（0–1 刻度）+ BusOff u32 + TxFull u32 + RxErr u8 + TxErr u8（2026-12-05 roboRIO 1.0 与 2026-12-09 roboRIO 2.0 均核实为 14 字节）；解码与桥接保持 0–1 原始比例，SwiftUI 实时卡片/历史图与 Tauri 界面统一换算为 0–100% 显示，历史图纵轴为 0–100%（#248）
  - 只发布 14 字节且五字段均可读的完整样本。`01 0e`、0–13 字节截断及未知更长布局不进入 `presentTags`，缺失字段不补 0；同包其他标签继续解码，标签声明长度越过报文末尾仍拒绝整包。重复标签中残缺副本不覆盖完整样本。缺标签与残缺标签均保留最近完整缓存，断链与切目标仍清空。依据 = 两代实物 14 字节样本与 #358 本机合成报文回归；短标签未在真机观察到。
  - FIRST Reporting 显示整数百分数。会话诊断的 `can` 保留一位小数，`.dslog` 的 CAN 字节除以 2 得百分数。`.wpilog` 的 `/DS/CAN Util` 保留 0–1 的 `double` 比例。例如原始 0.5 分别为 `50`、`50.0`、字节 100 和 `0.5`（#280）。
  - 有限值按 0–1 限幅。未收到首个标签、断联或读数非有限时，Reporting 显示 `-`，会话写 `null`，历史与 WPILog 跳过该 CAN 点。`.dslog` 断联时不写条目，连接期间缺测仍按原格式写 0，无法与真实零值区分。
- **遥测 tag 轮转节奏（2026-12-05 / 2026-12-09 两代实测一致）**：约 80% 应答为 8 字节裸头，`0x0E` CAN 约每 10 包（~5Hz）下发，`0x04`/`0x05`/`0x06` 各约每 50 包（~1Hz）轮转下发，偶见双 tag 组合；`DSModel` 与 `CoreBridge` 按 `presentTags` 增量保留，裸头不清缓存，断链与切目标统一清空（#223）

### TCP 1740

**帧**：`Size(u16 BE，含 ID 字节) + ID(u8) + Data`；`Size=0` 为 keepalive。

DS → robot：

- `0x02` 手柄描述符（插拔/排序变化时）：每手柄 = index u8 + isXbox u8 + type i8 + 名称(u8 前缀串) + 轴数 u8 + 轴类型 u8×n（0 X/1 Y/2 Z/3 Twist/4 Throttle）+ 按键数 u8 + POV 数 u8；type 枚举 -1 未知/0-1 XInput/20 HID Joystick/21 HID Gamepad 等。DS 恒发 6 条，空槽只带槽号与 type -1
- `0x07` 比赛信息：赛事名(u8 前缀串) + 类型 u8（0 None/1 Practice/2 Qual/3 Elim）
- `0x0E` Game Data：u8 前缀串

robot → DS：

- `0x0A` 版本信息：条目 = type u8（0 Software/2 CAN Talon/8 PDP/9 PCM）+ 未知 u16 + id u8 + 名称(u8 串) + 版本(u8 串)；**6 字节全零终止**
- `0x0B` 错误：时间戳 f32 + seq u16 + 未知 u16 + 错误码 i32 + flags u8（bit0 错误/bit1 LV 码）+ 详情/位置/调用栈（u16 前缀串×3）
- `0x0C` stdout：时间戳 f32 + seq u16 + 文本
- `0x04` Disable Faults：通信 u16 + 12V u16；`0x05` Rail Faults：6V/5V/3.3V u16×3

### 语义决策（本项目实现约定）

- **E-Stop 锁存**：沿 First DS 语义——E-Stop 后由「重启 robot code」解锁（Request bit2），不要求 roboRIO 断电（NI DS 旧体验的升级）；模拟器按此实现
- 失联判定 >1.25s；UI 心跳看门狗 >200ms 冻结使能（OpenDS 模式，报告 §6 决策 2）
- **手柄槽数恒为 6**（2026-12-06，ADR-0018）：控制包没有手柄计数字节，数组随手柄数变短时被移除的槽收不到任何 tag，机器人侧留着拔线前的最后一帧。空槽因此显式下发中性数据与 `type = -1` 描述符；超过 6 只时只发槽 0–5
- **手柄 tag 的长度上限**（2026-12-06）：UDP tag 载荷最多 254 字节（size 是 u8），TCP 帧载荷最多 65534 字节（size 是 u16）。轴在前、POV 在后，放不下的丢弃；声明按键数按 64 截断后再算按钮字节数，NI 与 MRC 两套编码器的手柄 tag 逐字节一致
- **Request 字节（0x08 重启 roboRIO / 0x04 重启代码）**：2026-09-18 二次核对 frcnetworking 原文（`....x...` = Reboot RoboRIO、`.....x..` = Restart Code），与本档案一致；可行性研究报告 v1.1 §3.1 曾误写「bit4 重启代码」，已在 v1.2 更正（代码实现自始按 0x04 落地，无行为变更）
- **手柄按钮元素取值约定**：只接受 usage page = Button(0x09) 或 GenericDesktop(0x01) 且编号 1…64 的输入按钮；Consumer 页（0x0C，音量/媒体键）的 usage 是千位级功能码，若当按钮号使用会使 0x0C tag 声明的按键数（按 64 位截断）与实际字节数（按原值 ⌈n/8⌉ 计算）不一致——真机核对该约定对 Logitech Attack3 / Extreme 3D Pro 的实际影响（见下「待实测（手柄）」）
- **XInput 布局手柄轴序归一**（2026-11-18 真机联调定案）：Xbox 系手柄（名称含 xbox 或厂商 045E）命中「六轴签名」（usage 升序恰为 X,Y,Z,Rx,Ry,Rz；Z/Rz 为 0…255 类非对称扳机量程；其余四轴对称量程）时，按官方 FRC DS 的 XInput 手柄轴序下发——usage 序 `[左X, 左Y, 左扳机, 右X, 右Y, 右扳机]` → XInput 序 `[左X, 左Y, 左扳机, 右扳机, 右X, 右Y]`，且 Y 族翻转符号（实测样本飞智冰原狼 4 USB 模式自报 Xbox 360 签名 045E:028E，Y 族「上=+1」与 FRC 约定「上=-1」相反）。实测教训：按 usage 序原样透传时，机器人侧 WPILib `XboxController` 读 axis4（RightX）得到的是右摇杆 Y——旋转绑到「上下拨」、右摇杆 X 误入右扳机槽位（推过半即触发绑在 RightTrigger 上的动作）。非六轴签名或非 Xbox 自报的设备维持 usage 序透传（官方 DS 对 HID Joystick 类亦如此）。实现 Sources/DSCore/XInputAxisOrder.swift（单测 DSCoreTests xinputAxisOrder*）；蓝牙模式布局未实测，命中不了签名时自动退回透传

## MRC（SystemCore / MrcCommDaemon，Comm Version 2）— 已核查（编码器已实现）

依据：Compatibility Proxy 逆向文档 DS_MRCCOMM_UDP_PROTOCOL.md（2026-09-16 核查；双端反汇编交叉验证）。实现 Sources/DSCore/MRCPackets.swift + CRC32C.swift。

- 控制包（UDP 1110，6B 头 + tags）：seq u16 BE / **ver 0x02** / ctrl（bit0 Test、bit1 Auto、bit2 Enabled、bit3 FMS、bit7 E-Stop）/ request（**bit0 RequestNormal，清零停机**）/ alliance 0-5；tags：0x0C 手柄（同 NI 框架；轴负数÷128 非负÷127；同样恒为 6 槽、按钮字节同样按 64 截断）、0x07 match time f32 BE
- 应答（回送源端口，24B 头）：seq u16 BE 回显 / ver / ctrl（bit0-1 mode 0 Unknown/1 Auto/2 Teleop/3 Test、bit2 Enabled、bit5 HasCode、bit7 E-Stop）/ status（**bit0 WatchdogFed 每包必须**，连续 >4 缺失 → DS「Watchdog Not Fed」；bit5 HasUserCodeReady + bit6 HasUserCode 同置才清「无代码」）/ batt（整数+分数/256）/ flags / 保留 8B / payload CRC32C LE / **header CRC32C（只算 [0..20)）LE**；CRC32C Castagnoli 0x82F63B78，向量 "123456789"→0xE3069283
- 0xFF 错误包（8B）：版本不符时 [seq][0xFF][errorCode][0×4]，观察值 101
- 手柄输出 tag **0x2E**（UDP 或 TCP）：6 槽 × 11B = RGB LED + 左/右/左扳机/右扳机 rumble u16 BE
- TCP 1740 同帧格式；robot→DS **0x13 OpMode 列表**（自定义大端二进制非 protobuf：count + 每项 u8 前缀 name/group/desc（≤64B，任一为空整表拒绝）+ u64 BE hash（bit56-57 模式、bit58 enabled）+ u32 BE 文字色/背景色）；DS 忽略 /Dscomm/* 的远程 NT4 写入——OpMode 列表必须走 TCP
- **金样本**：文档 §8 实测包（seq 0x0123/有码/失能/12.0V/0x2E 全零 tag，92B）——本仓编码器已逐字节复现（DSCoreTests mrcGoldenPacketTests）
- **NT4 平面（6767，DS 侧 server，MrcComm 反连）**：OpMode 选择/告警/显示走此通道——**已实现**（`Sources/DSCore/NT4Server.swift`：BSD 套接字 + 手写 WebSocket，JSON 文本帧 publish/subscribe/announce + msgpack 二进制值帧 + ProtobufLite ControlData；20ms tick 下发控制字/手柄/OpMode hash/GameData，NT4 为 2027 权威控制面，优先级高于 UDP）。异构联测已通过：Compatibility Proxy `robot_sim.py` 侧实测 UDP V2 控制流、TCP 0x13 OpMode 下发、NT4 握手 + 26 主题 announce + 541 条 ControlData（≈45Hz）protobuf 解析全通（2026-09-16）

### 待实测（MRC/SystemCore）
- [ ] 真机 SystemCore 抓包比对（现行依据为逆向文档 + robot_sim 语义）
- [ ] **SystemCore 摄像头流**：真实流协议未核查（无实机，禁止猜字段）。现状 = MatchSticksDriverStaionSim 自定义 **MOCK 通道**（127.0.0.1:6769，HTTP GET `/frame.jpg` 单帧 JPEG，按需生成）+ DS 侧显示槽位（摄像头页，点按刷新 + ≥1s 限流，RateLimiter 可注入时钟有单测）；真机抓包后按实物替换数据源，槽位与限流交互保留（2026-10-01，Phase 4）
- [x] NT4 6767 握手与 /Dscomm/Control/ControlData 写入路径——已实现并以 robot_sim.py 联测通过（2026-09-16）；**/Dscomm/OpModeSelection 等机器人侧回写主题的键位仍以真机为准**
- [ ] console/error 的 TCP tag id（0x0B–0x19 范围内，具体值待核）
- [ ] 0x2E rumble 值到物理手柄的映射（Phase 4 震动测试——**协议侧已核查**（2026-10-01）：`MRCPackets.slotOutputsTag` 编码金样本 + 应答器/DS 端到端同值断言 + DS 手柄页呈现；仅物理手柄驱动效果待真机）


## 待实测（真机核对清单 — NI）

- [ ] 控制包/应答包逐字节抓包比对（协议年份 2025/2026 变体是否存在字段漂移）
- [ ] 0x0C 手柄 tag：多手柄时确为「每手柄一 tag」还是单 tag 多条目（两实现兼容性以真机为准）
- [ ] 0x0F/0x10 首连触发条件：requestDate=1 的确切时机与 DS 重发策略（2026-12-25 roboRIO 2.0 真机复验 #222 通过：会话 0 与主会话 5 轮 `requestDate=1` 簇均在 0.12–3.36ms 内发出 `0x0F`+`0x10`，roboRIO 2.0 在 19.04–39.67ms 内清零 `requestDate` 并保持 0；清零后普通断连重连不一定再置 1，重启或通信栈完整重启后会重发 `requestDate=1`，DS 在新主机建链时重置并发送一次。roboRIO 1.0 实机表现仍待补测）
- [ ] TCP keepalive 频率与描述符重发时序（2026-12-09 roboRIO 2.0 实测 DS 侧 keepalive 约 3.6/s、干净重组 RIO→DS 仅见 `0x0B`/`0x0C` 未见 `0x0A` 版本帧；2026-12-25 roboRIO 2.0 真机复验 #224 通过：实体 XInput 手柄 `Flydigi Direwolf 4` 在 11 帧 `0x02` 描述符中，7 帧非空槽均含 `axisCount=6` 与 `axisTypes=[0,1,2,3,0,1]`，4 帧全空槽为 `type=-1`，与随后 UDP `0x0C` 6 槽轴数 11/11 一致。多款其他手柄与 roboRIO 1.0 仍待复测）
- [ ] PDP 0x08 布局（当前跳过）；Disk 0x04 在 roboRIO 1.0/2.0 实物中的 8 字节 payload 最终语义确认
- [ ] FMS 1115 路径（季外赛 Cheesy Arena 扩展时核对）
- [ ] roboRIO 1.0 与 2.0 在同一实现下行为一致性（2026-12-09 已核实两代失能态 UDP 遥测格式与轮转节奏一致；使能/急停/版本帧及 roboRIO 1.0 后台 50Hz 复测仍待完成）

## 待实测（手柄 HID → DS 报文）

建档依据：2026-09-18 通读自查（`JoystickData.povAngle` 与按钮过滤的实现说明见上方「语义决策」）。

- [ ] **hatswitch 角度次序**：本项目按「有效位从 1 起、顺时针 0° 起（1 = 正北，+45°/位）」直序映射；HID Usage Tables 的 8 位帽用法表次序为 NE,NW,SW,SE,N,W,S,E（1=NE），两者不同。中立态判定（0…8 与 1…8 描述器的 0 = 未按）已按声明逻辑范围实现并有单测（DSCoreTests povHatTests），**角度次序需实物设备矩阵核对后才改判**，不凭文档记忆
- [ ] 每款手柄的 POV 上报值与 NI DS / First DS 显示一致性（Attack3 的 hat、Extreme 3D Pro 的 POV）
- [ ] 按钮过滤约定（只取 Button/GenericDesktop 页 ≤64）在带媒体键的手柄上的实际按键编号连续性
- [x] ~~0x0C tag 的轴 usage 顺序（本项目按 usage 升序 X,Y,Z,Rx,Ry,Rz,Slider,Dial,Wheel）与 roboRIO 侧 `setAxis` 索引语义对应~~ **2026-11-18 已核查**：真机（roboRIO + WPILib XboxController）期待 XInput 轴序，与 usage 序不一致；对 XInput 六轴签名设备已按官方 DS 归一（见上「语义决策·XInput 布局手柄轴序归一」），其余布局维持 usage 序待实物矩阵核对
