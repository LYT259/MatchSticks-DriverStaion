# MatchSticks Driver Station

[English](README.md) | **简体中文** | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station 是一款免费的 **macOS 原生 FRC 驾驶站**，给习惯用 Mac 操作机器人的队伍使用。它同时支持 **roboRIO 1.0 与 roboRIO 2.0**（NI 协议），并实验性地支持 **SystemCore**（MRCCOMM V2）；界面严格遵循 Apple 设计语言——用起来像一个真正的 Mac 应用，而不是移植品。应用本身只提供 macOS 版本——**不提供 Windows / Linux 版 App**（这两个平台只参与自动化测试）。

[**下载最新版本**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**在 GitHub 上点 Star**](https://github.com/LYT259/MatchSticks-DriverStaion) · [反馈问题](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **仅限练习。** 第三方驾驶站不得用于正式比赛（规则 R710 / R901）。MatchSticks Driver Station 是练习、调试与台架测试工具。

## 快速上手

1. **下载**：在 [Releases 页](https://github.com/LYT259/MatchSticks-DriverStaion/releases) 下载 macOS 的 `.dmg`，把 **MatchSticks Driver Station** 拖进 **Applications**。
2. **首次打开**：macOS 15 及以后需要到 **系统设置 → 隐私与安全性 → 「仍要打开」** 确认一次（免费、未经公证的分发方式，每台 Mac 只需一次）。
3. **连接机器人**：填入队号，选择 roboRIO 或 SystemCore，并在 macOS 询问时允许 **本地网络** 权限——连不上机器人时先检查这个权限。还没有机器人？在 Connection 页启动 **内置 roboRIO 模拟器**，就能驾驶一台虚拟机器人。

界面语言：**简体中文 / English**。

## 它能做什么

- **驾驶** —— Teleop / Autonomous / Test，Enable / Disable，带 FMS Foghorn 音效的 **E-Stop**、E-Stop 复位、联盟站位与比赛计时，远程 **重启 roboRIO** 和 **重启机器人代码**。
- **像正式比赛一样练习** —— Practice 时间线回放 2022–2026 的官方赛程，带阶段音效、可拖动调整的分段时长和 A-Stop，没有 FMS 也能完整演练一场比赛。
- **随时随地连接** —— 通过 mDNS、静态 `10.T.E.2`、USB 或手动 IP 找到 roboRIO；先探测 Radio（OM5P 或 Cudy TR1200 等第三方路由器）再连机器人；在 Clash Verge 系统代理与 TUN 模式下保持直连，不用加规则。
- **用手柄开车** —— 支持所有 HID 操纵杆与游戏手柄（Attack3、Extreme 3D Pro、Xbox、PlayStation、罗技、冰原狼 4 等），有真实的手柄外观图、实时轴 / 按键 / POV 显示、槽位排序与槽位锁定。
- **看清机器人状态** —— Robot 页显示链路质量与丢包率、每核 CPU、内存、磁盘、CAN 总线健康度、电源故障计数与版本信息，还有电池电压、CPU 和链路质量的历史曲线。
- **读懂机器人** —— 机器人控制台、错误消息和驾驶站事件流集中在一处。
- **留下记录** —— 每次连接都会写出可直接用 AdvantageScope 打开的 `.dslog` 与 `.wpilog`；收发包可以录制下来，再用模拟器逐字节回放。
- **安全优先** —— 未连接、E-Stop 锁存或看门狗异常时拒绝使能；通信中断或应用卡死时自动让机器人失能。
- **迷你驾驶站** —— 一个始终置顶的小窗口，显示状态、Enable / Disable / E-Stop 与电池，适合放第二块屏幕。
- **内置 WebUI** —— 在浏览器打开 `http://127.0.0.1:6768` 即可查看日志、设置与安全状态（仅本机）。
- **快捷键** —— `Space` 急停 · `Enter` 失能 · `[ + ] + \` 使能 · `Esc + I` 急停复位 · `F1` 重扫手柄。

## 下载

| 平台 | 下载 |
| --- | --- |
| macOS 14+（Apple Silicon 与 Intel） | `MatchSticks-DriverStaion-<版本>.dmg` —— universal 版，在每个 Release 的 **Assets** 区域 |
| Windows | **不提供** —— Windows 只参与自动化测试，没有可安装的 App |
| Linux | **不提供** —— Linux 只参与自动化测试，没有可安装的 App |

用同一 Release 里的 `SHA256SUMS` 校验下载（`shasum -a 256 -c SHA256SUMS`）。

## 如何更新

- 应用启动时会检查更新并在 **后台自动下载** 新版本。工具栏会出现一个圆形下载按钮，点一下可看到 0% → 100% 的进度，下载完成后再点一下即可 **重启并安装**。
- 在设置里选择 **stable** 或 **beta** 通道。两条通道读同一个发布源，beta 版本只会推送给选择 beta 通道的用户。
- 机器人 **使能中**、**已连接** 或 **急停锁存** 时不允许为更新重启——按钮会说明原因。没有强制更新，也没有全屏弹窗。
- GitHub 暂时连不上（比如刚连上机器人 Radio 的网络）时，应用会在后台持续重试，不会打扰操作。
- **从 v0.1.0-alpha.7 或更早版本升级？** 2026 年 11 月更换了更新签名密钥，旧版本无法验证新更新——请 **手动安装一次** v0.1.0-beta.20261128.1 或更新版本，之后应用内更新恢复正常。

## 已知问题与限制

- **仅限练习** —— 不得用于正式比赛。
- **仅 macOS。** Windows 与 Linux 只在协议核心层面参与验证，没有可安装的 App。
- **真机联调仍在进行** —— 实体手柄震动、SystemCore 摄像头流等已在协议侧实现，等待台架验证（见仓库内的台架手册）。
- **应用内更新对真实 GitHub 发布源的升级尚未在真实客户端上实测**；Cloudflare 镜像尚未部署。如果没看到更新，请直接从 Releases 页下载 `.dmg`。

## 隐私

- 应用完全在你的 Mac 上运行。机器人连接、日志与录制文件都留在这台电脑上。
- 除了机器人，唯一的网络流量是 **更新检查**——从 GitHub 下载发布源。不会上传任何关于机器人或队伍的信息。

## 文档语言

README 与 Release 说明提供 **English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית** 八种语言。应用界面语言为 **简体中文 / English**。

## 反馈与支持

- 发现问题或有想法？请提 [Issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues)。
- 如果 MatchSticks Driver Station 对你的队伍有帮助，欢迎 [点一个 Star](https://github.com/LYT259/MatchSticks-DriverStaion)。

## 开发者

构建方法、仓库结构、分支模型、三平台验证门禁与发版规则见 [docs/development.md](docs/development.md) 与 [docs/release-kit.md](docs/release-kit.md)；架构决策见 [docs/decisions/](docs/decisions/)。

## 许可与署名

- 许可证：**Apache-2.0**（见 [LICENSE](LICENSE)）。
- 协议事实来源：[docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) 与 [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/)。
- MatchSticks Driver Station 是独立项目，与 FIRST 及 Apple 无关联。
