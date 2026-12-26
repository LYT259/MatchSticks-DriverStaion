# ADR-0030：联机练习房间免网线蓝牙传输原型与可插拔边界

- 状态：已接受（Accepted）
- 日期：2026-12-25
- 关系：承接 [ADR-0017](0017-multiplayer-room-protocol-and-host-authority.md)（房间协议与房主权威）、[ADR-0020](0020-multiplayer-room-transport-and-discovery.md)（局域网传输与发现）与 [ADR-0024](0024-multiplayer-room-tauri-host-bridge.md)（Tauri 宿主安全接线），并同步参考 [ADR-0029](0029-stable-adhoc-designated-requirement.md)（ad-hoc 外层固定 `identifier` 签名要求）。本条不改协议 v1 帧格式，不改 TCP/UDP 19795 局域网实现，不放宽 [ADR-0015](0015-effective-control-safety-contract.md) 与 [ADR-0021](0021-tauri-shell-safety-parity.md) 的任何安全门禁。
- 编号核查：2026-12-25 检查全部分支的 `docs/decisions/`，最大号为 `0029`（PR #527 占用）；本条取 `0030`。

## 背景

现有局域网联机（TCP/UDP 19795）依赖直连网线、交换机或公共 AP。赛场训练中还有一类常见工况：每台电脑唯一的无线网卡连着各自隔离的队内 Radio，现场又没有网线与交换机。为了在不改动任何 Radio 配置的前提下实现多台 DS 同步倒数与阶段切换，本条定稿免网线蓝牙传输的技术基线、可插拔边界与三阶段原型验证门禁。

正式接入桌面 UI 与生产通道之前，必须先经由独立原型打穿射频稳定性、6 机并发极差、50Hz Wi-Fi 共存与平台权限风险。

## 决策

### 1. 统一协议基线与 BLE 角色拓扑

三平台（macOS、Windows、Linux）统一采用 **BLE GATT** 承载房间同步消息：

- 排除 BLE L2CAP CoC：Windows WinRT 缺少用户态 API，无法覆盖三平台。
- 排除 Bluetooth Classic（RFCOMM / L2CAP）：macOS `IOBluetooth` 强制系统级配对且多路稳定性差，破坏免配对的附近入房体验。

BLE 物理主从角色（Central / Peripheral）与 ADR-0017 应用层主从角色（房主 / 成员）解耦，存在两种可选拓扑：

- **方向 A（房主 = Peripheral，5 成员 = Central）**：发现最直觉，无 Peripheral 能力的老旧 Windows 电脑或未配置策略的 Linux 电脑也能入房；风险在于部分 Windows 网卡在首个 Central 连入后停广播，macOS 与 Windows 的 Peripheral API 无法强断单个 Central，Linux BlueZ 必须走 per-device `AcquireNotify` 防止单播串包。
- **方向 B（房主 = Central，5 成员 = Peripheral）**：天然物理单播、三平台均可主动断开异常对端且 5 路并发成熟；代价是每台成员机都必须具备 BLE Peripheral 广播能力。

**拍板结论**：Stage P1 同场实测方向 A 与方向 B，以 Windows 与 Linux 实机的 5 路并发与单播隔离数据定稿。Stage P0 的纯软件仿真抽象层同时承载两种角色方向。

### 2. 分阶段验证范围与门禁驱动

先走三阶段独立原型，全部通过量化 Go/No-Go 门禁后，再另立正式通道接入方案与 UI 交接契约：

1. **Stage P0（内存协议仿真）**：在 `Sources/DSCore/` 与 `Tests/DSCoreTests/` 落地零平台依赖的 `BT-SAR` 分片重组、6 码派生发现与内存 BLE 仿真引擎，三平台 `DSCoreTests` 全覆盖。
2. **Stage P1（2 机跨平台 CLI 实测）**：Mac、Linux 与 Windows（实体机或虚拟机直通物理 USB BT 5.0 适配器）两两互通，同场对比方向 A 与方向 B，实测 MTU、发现耗时、单程延迟、断链时延、Linux 非 root 策略与 macOS ad-hoc `.app` 蓝牙 TCC 行为。
3. **Stage P2（6 机满员 + 50Hz Wi-Fi 共存压测）**：1 房主 + 5 成员连续 20 局，同时叠加 50Hz 机器人 UDP 控制环与 5GHz / 2.4GHz 对照，核查全员同步极差与控制环干扰。

原型阶段不修改既有 TCP/UDP 19795 局域网代码，不改动 UI、C ABI 契约或发版链。

### 3. 代码落点与零 GPL 依赖

分层解耦，确保三平台协议核心可移植且不触碰 GPL 传染红线：

- **纯 Swift 逻辑放 `Sources/DSCore/`**（后续接入时桥接层放 `Sources/DSCoreFFI/`）：`BT-SAR` 分片重组器、6 码发现编解码、对端路由、有界出站队列与安全裁决。只允许 `import Foundation`，零平台 API。
- **三平台蓝牙系统 I/O 放独立 Rust crate**（未来接入 `app/src-tauri`）：macOS 调 `CoreBluetooth`；Windows 复用现有 `windows` crate 的 WinRT 蓝牙接口；Linux 复用现有纯 Rust `zbus` 直调 BlueZ D-Bus。
- **许可证红线**：严禁静态或动态链接 GPL-2.0 的 `libbluetooth`，也不引入 `libdbus-1` C 链接。

### 4. `BT-SAR` 4 字节流控分片重组

回查源码重算现行 `MSRM` v1 帧长：心跳 26B，满员 6 人全 32B 上限名时 `.running` 态 `.snapshot` 为 546B、`.finished` 态 `.snapshot` 为 547B、`.finished` 态 `.joined` 达 563B，协议上限 `MatchRoomProtocol.maxFrameSize` 为 1024B。BLE GATT 单属性硬上限 512B，常见单次 Notify 净载荷仅 244B，退化最小 ATT MTU 23B 时净载荷仅 20B。

为保持 ADR-0017 `MSRM` v1 帧格式零改动，BLE 传输层内部包裹 4 字节 `BT-SAR` 头：

| 字节 | 字段 | 说明 |
| --- | --- | --- |
| `[0]` | `flags` | bit0 = `START`（`0x01`），bit1 = `END`（`0x02`），bit2..7 保留位必须为 0 |
| `[1]` | `msgSeq` | 发送方按独立对端链路递增（0..255 回绕），每条完整 `MSRM` 帧 +1 |
| `[2]` | `fragIdx` | 当前分片序号（0 起，须小于 `total`） |
| `[3]` | `total` | 总片数（1..64） |
| `[4..]` | `chunk` | `MSRM` 帧切片（每片长度不超过 `writePayloadLimit - 4`） |

三种目标档位的分片上限：

- 23B ATT MTU（写载荷 20B，净数据 16B/片）：1024B 上限帧需 64 片（正好落在 `total <= 64`）。
- 244B 典型 DLE 载荷（净数据 240B/片）：26B 心跳 1 片，547B / 563B 需 3 片，1024B 需 5 片。
- 512B 最大安全写载荷（净数据 508B/片）：26B 心跳 1 片，547B / 563B 需 2 片，1024B 需 3 片。

流控与 fail-closed 规则：

- 每条对端链路维护独立的 `BT-SAR` 发送序号与有界出站队列（默认 64 帧 / 32 KiB / 队首滞留 2s），逐片遵守 OS 反压，绝不静默丢片。
- 接收端在首片即校验 `MSRM` 魔数、协议版本 1 与声明负载长度（不超过 1010B）。
- 保留位非 0、`total == 0` 或 `> 64`、`fragIdx >= total`、缺 `START`/`END`、乱序或漏片、`msgSeq` 跳变（含半帧中途与跨帧跳变）、累积超 1024B、末片总长与声明长度不符，或半帧超 5s 超时，一律立即丢弃半帧并按链路损坏处理（成员端立刻触发 `linkLost`，房主端摘除或拉黑该对端）。重组完成后的整帧再交 `MatchRoomFrame.decode` 验 CRC32C 与业务字段。

### 5. 6 码派生 128-bit Service UUID 与 `RoomMeta` 发现

macOS `CBPeripheralManager` 拒绝 `ServiceData` 与 `ManufacturerData`，Windows `GattServiceProvider` 不允许自定义 `LocalName`。三平台共同支持的可连接广播载体只有 Primary 128-bit Service UUID。

- **固定命名空间 `MSRM_BLE_NS`**：`bd0a2b60-7313-5793-bc25-f069ae47b733`（RFC 4122 UUIDv5 派生自 `room-ble.matchsticks.ghfrc.org`）。
- **服务 UUID 派生**（RFC 4122 UUIDv5，使用纯 Swift SHA-1，6 位房间码原样保留前导零）：
  - 方向 A（房主广播）：`UUIDv5(MSRM_BLE_NS, "msrm-ble-v1:" + roomCode)`
  - 方向 B（成员广播）：`UUIDv5(MSRM_BLE_NS, "msrm-ble-v1-member:" + roomCode)`
  - 两种拓扑前缀独立，互不碰撞。
- **固定 GATT 特征 UUID**（同命名空间派生）：
  - `RoomMeta`（Read）：`0747efea-4b19-54f9-b3ab-2bb920583bd7`
  - `ClientToHost`（Write）：`cebee21d-d5c2-5167-8b69-ba2e5e371e6e`
  - `HostToClient`（Notify）：`e0c5a347-f201-5904-9d13-6455bf5911b3`
- **Legacy 31B 广播包**：`Flags (3B)` + `Complete 128-bit Service UUID (18B)` = 21 字节，不依赖 BLE 5 Extended Advertising。
- **`RoomMeta` 线缆格式**（最长 35 字节）：`version (1B = 1)` + `flags (1B，bit0 = 拓扑方向，bit1..7 必须为 0)` + `nameLen (1B，1..32)` + `displayName (1..32 字节严格 UTF-8，须过 MatchRoomText.isValidName)`。截断、尾随字节、超 32B、非法 UTF-8、未知版本或非零保留位一律拒收。
- **零凭据泄漏**：广播包与 `RoomMeta` 绝不包含 `resumeToken`、`roomID`、明文 `roomCode`、成员名单或队号。

### 6. 原型阶段加密档位与诚实边界

原型阶段沿用 ADR-0017 与 ADR-0020 的同一明文信任模型（明文 `MSRM` v1 帧 + 6 码派生 UUID），先集中验证射频稳定性、6 机同步极差与 50Hz Wi-Fi 共存。正式并入生产通道前，再评估是否基于 6 位房间码在应用层叠加 PAKE / AEAD 防止无线窃听。

诚实边界：6 位数字空间只有 $10^6$ 种组合，知晓固定命名空间的旁观设备可在毫秒级离线预建哈希表反推房间码。该方案用于赛场互信环境下防误入，不防主动无线窃听与离线反查。

### 7. 平台权限与 Linux 免 root 策略

- **Linux 免 root**：绝不要求用 `sudo` 运行 Driver Station。`.deb` 安装包附最小权限 D-Bus drop-in 策略（`/usr/share/dbus-1/system.d/org.ghfrc.matchsticks-ble.conf`，仅对 `bluetooth` 组放行所需回调接口，不开放 `own="org.bluez"`）。AppImage 便携用户未配置策略时，在自检页清晰降级为「仅加入房间」，并给出单条策略配置命令。
- **macOS 蓝牙 TCC 与 ADR-0029 同步**：打包 `.app` 须补齐 `NSBluetoothAlwaysUsageDescription`（及中英 `InfoPlist.strings`）。[ADR-0029](0029-stable-adhoc-designated-requirement.md) 已通过 `scripts/sign-app.sh` 将外层 `.app` 的 Designated Requirement 固定为 `identifier`，缓解 ad-hoc 每次重签导致 `cdhash` 漂移的问题；但 Tauri `.app` 的蓝牙 TCC 授权持久化与弹窗行为仍须在 Stage P1 实测，不能拿命令行原型继承终端权限的结果替代。

### 8. 安全红线 3 映射（与 TCP 同等 Fail-Closed）

蓝牙传输与既有 TCP 通道遵守同一套安全契约，无任何豁免：

- **单播硬隔离**：`audience == .sender` 的事件（`.joined`、`.rejected`）只向发出命令的唯一对端写入。目标对端已离线或已拉黑时直接丢弃并记 `.unicastUndeliverable`，绝不降级广播。广播事件只发给已关联在册成员的对端。
- **慢对端隔离**：每个对端独立出站队列与队首滞留超时（默认 64 帧 / 32 KiB / 2s）。慢对端溢出或滞留立即摘牌（无法物理强踢的 Peripheral 平台同步软件拉黑并拒收后续分片），绝不拖垮房主或其他健康成员。
- **全工况当帧失能且先于写回调**：无线硬断链、蓝牙关闭（`poweredOff`）、授权撤销（`unauthorized`）、不支持（`unsupported`）、房主静默超时（`hostTimeout = 5s`）、`BT-SAR` 链路损坏或帧解码失败，均立即触发 `.disableAndAbort` 且严格先于任何蓝牙写或断链回调交付上层。
- **重连与 30s 总期限**：蓝牙关闭期间暂停重连；授权撤销时赛中直接停机并销毁会话。重连总期限沿用 `roomLostTimeout = 30s`，超期直接退房，之后蓝牙或链路恢复也不重连。期内重连成功只恢复身份与站位，清零 Ready，不自动补入进行中的局次。
- **静态安全守卫**：新增的纯 Swift 蓝牙 P0 源文件全部纳入 `MatchRoomProtocolTests` 的静态扫描，仅允许 `import Foundation`，禁止出现任何机器人控制字、安全门、线程、套接字或蓝牙平台框架符号；发现层文件额外禁止 `ResumeToken`、`MatchRoomID`、`roomID` 以及任何房间帧与状态机符号。

## 量化 Go / No-Go 门禁（Stage P1–P2 实机评估用）

全部门禁通过后才评估接入正式通道与 UI，任一条不达标即收缩支持矩阵或终止蓝牙方案：

| 门禁项 | 量化通过线 | 不达标处置 |
| --- | --- | --- |
| 6 机并发稳定度 | 1 房主 + 5 成员连续运行 30 分钟且不少于 20 局，0 次非预期断链，0 次帧损坏漏检 | 若方向 A 在 Windows / Linux 撑不住 5 路，改用方向 B 或收缩房主支持平台 |
| 全员同步极差（`max - min`） | 起跑、Transition、Teleop、结束四切点 P95 ≤ 250 ms，Max ≤ 350 ms | 评估调整广播周期或滤波窗口；仍超 350 ms 则放弃蓝牙同步赛 |
| 6 码发现耗时 | 周边至少 10 台无关 BLE 设备干扰下，20 次冷启动发现 P95 ≤ 3.0 s | 调整广播与扫描参数；仍超时则排查系统限流 |
| 安全停机与断链时延 | 本机 Return / Space ≤ 20 ms；房主主动中止或关房 ≤ 100 ms；无线硬断链或关蓝牙 100% ≤ 5.5 s 触发 `disableAndAbort` 且之后零误使能 | 安全一票否决，阻断并入 |
| 单播防泄漏 | 抓包与旁观端日志核验 0 字节 `resumeToken` 跨成员泄漏 | 若目标 BlueZ 版本不满足单设备隔离，禁止其作方向 A 房主或切方向 B |
| 50Hz Wi-Fi 链路共存 | 叠加 6 机 5Hz 武装倒数时，各 DS 的 50Hz 机器人 UDP 保持 ≥ 49.5 Hz、0 看门狗、0 连续丢包超时 | 明确记录频段冲突警示或判 No-Go |
| 许可证与免 root | 全链路 0 个 GPL / AGPL 库链接；Linux 非 root 路径可复现 | 绝不妥协红线 |

## 影响（Stage P0 / Stage P1 原型范围）

- **Stage P0**：在 `Sources/DSCore/` 新增纯 Swift、零平台依赖的原型文件（`MatchRoomBluetoothSAR.swift`、`MatchRoomBluetoothDiscovery.swift`、`MatchRoomBluetoothEngine.swift`），在 `Tests/DSCoreTests/` 新增跨平台内存仿真回归测试并扩展 `MatchRoomProtocolTests.swift` 的静态安全守卫。
- **Stage P1**：新增独立原型 C ABI（`Sources/DSCoreBluetoothProtoFFI/`，纳入同一套静态安全守卫，零控制面符号）与三平台独立 Rust BLE GATT 原型 crate（`crates/mds-ble/`，含 macOS `CoreBluetooth` ObjC 薄桥、Linux 纯 Rust `zbus 5` + 每设备 `AcquireNotify` fd 单播、Windows WinRT 后端骨架、无头命令行 `mds-ble-proto`、Linux 免 root D-Bus drop-in 模板与 macOS 临时 `.app` TCC 探测脚本）。
- 既有 TCP/UDP 19795 局域网实现、UI、`DSCoreFFI`、`app/`、`scripts/` 与发版链零改动。

## Stage P1 阶段性实机结果与诚实边界

已完成 macOS（Apple 蓝牙控制器 / CoreBluetooth）↔ 实体 Linux（Intel AX210 / BlueZ 5.85，非 root 用户）双机实测与静态/离线验证；**Windows 物理蓝牙硬件尚未实测**（WinRT 后端已完成源码实现，全平台 Swift `DSCoreBluetoothProtoFFI` 与 `DSCoreTests` 由三端 CI 验证）。

1. **零 GPL 依赖与免 root 已实机验证**：Linux `ldd` 与 macOS `otool -L` 确认 `mds-ble-proto` 0 个 `libbluetooth` / `libdbus` 链接；Linux 非 root 用户经纯 Rust `zbus 5` 成功完成 `RegisterApplication` + `RegisterAdvertisement`（约 `109 ms`），并由 BlueZ 5.85 签发每设备独立 `AcquireNotify` seqpacket fd（拒绝退回全局 `PropertiesChanged`）。
2. **Mac Central ↔ Linux Peripheral（方向 A2 与方向 B1 均全链路通过）**：
   - 协商 ATT MTU `517 B`（GATT 有效载荷 `512 B`，整帧单包/双包送达，0 丢帧）；
   - 方向 A2（Linux 房主 Peripheral ↔ Mac 成员 Central）：入房 RTT `91.59 ms`；10 轮双向 Ready 往返 RTT `min 34.65 ms / P50 53.98 ms / P95 143.58 ms`（单向约 `27 ms` P50 / `72 ms` P95）；
   - 方向 B1（Mac 房主 Central ↔ Linux 成员 Peripheral）：发现并建链 `4.13 s`，入房 RTT `90.52 ms`；10 轮双向 Ready 往返 RTT `min 34.68 ms / P50 69.97 ms / P95 164.23 ms`；`matchStarted` 同步后房主主动关房，房主本机 `0.37 ms`、成员经无线约 `20 ms` 触发 `disableAndAbort(roomClosed)`；
   - 赛中硬杀（`SIGKILL`）Linux 房主进程（宿主机 `bluetoothd` 维持静默半开链路）：Mac 成员端在 ~`3.9 s` 内由 `2 s` `sendStallTimeout` 抢先于 `5 s` 房主超时捕获静默链路，严格按 `disableAndAbort(hostLost)` → `hostLost` → `linkDown(sendStalled)` → 取消 BLE 链路顺序停机并清零 Ready；主动断开链路后 Linux 房主侧 `AcquireNotify` `POLLHUP` 在 `0.22 ms` 内摘除对端。
3. **关键真机发现 — 默认非实验版 BlueZ 5.85 双模抢道问题（方向 A1 与 B2）**：
   - 当 Linux 作 Central 去连接 macOS Peripheral 时，Linux 能在 `101–403 ms` 内扫到 128-bit 服务 UUID；但因 macOS `CBPeripheralManager` 广播 `AdvertisingFlags=0x1a`（双模 BR/EDR+LE）及公开地址，默认非 `--experimental` 且 `ControllerMode=dual` 的 BlueZ 5.85 调用 `Device1.Connect()` 会按 `select_conn_bearer()` 优先拉起 Classic BR/EDR SDP/HFP/A2DP 并被 MacBook 拒绝超时（`PreferredBearer="le"` / `Bearer.LE1.Connect()` 仅在实验模式下生效，`ConnectProfile(0x1801)` 亦返回不支持）。
   - 该问题同时影响方向 A1 与方向 B2，是后续 Stage P1 补测 Windows 及 Stage P2 拓扑定稿必须纳入的真实平台约束（原型代码已暴露 `PreferredBearer="le"` / `Bearer.LE1.Connect()` 优先探测，并同步修复了实机发现的两处协议与驱动缺陷：`MatchRoomBluetoothClientEngine.step()` 在 `.entry` 期误停发现，以及三平台 `stop_advertising()` 误卸载活跃 GATT 服务）。
4. **macOS `.app` TCC 探测**：无 `.app` 包壳的裸 CLI 进程无 `NSBluetoothAlwaysUsageDescription`，`CBManager.authorization=notDetermined` 且拒绝进入 `PoweredOn`；经 `scripts/sign-app.sh` 签发的最小 ad-hoc `.app`（外层固定 `identifier` DR，改版重签更换 `CDHash` 后外层 DR 不变）通过 `codesign --verify --deep --strict` 且完整跑通上述双机无线实测。独立双击经 LaunchServices 启动的跨升级 TCC 持久化仍须在后续接入 Tauri `.app` 时人工确认一次。
