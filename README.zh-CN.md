# MatchSticks Driver Station

[English](README.md) | **简体中文** | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

一款给用 Mac 的 FRC 队伍用的免费驾驶站。支持 roboRIO 1.0 / 2.0（NI 协议），实验性支持 SystemCore（MRCCOMM V2）。界面按 Apple 的设计语言来做，有简体中文和英文两种语言。

[下载](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [问题反馈](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ 仅限练习。第三方驾驶站不得用于正式比赛（R710 / R901）。

## 能做什么

- Teleop、Autonomous、Test 三种模式，Enable / Disable，带 FMS Foghorn 音效的急停，联盟站位与比赛计时，远程重启 roboRIO 或机器人代码。
- Practice 时间线回放 2022–2026 的官方赛程，带阶段音效、可调分段和 A-Stop，没有 FMS 也能完整练一场。
- 通过 mDNS、`10.T.E.2`、USB 或手动 IP 连接；先检查 Radio（OM5P、Cudy TR1200 等第三方路由器）。按 Cudy 教程配置时 Radio IP 留空，DS 探测 `10.T.E.1`，roboRIO 通过 IP/MAC 绑定使用 `10.T.E.2`。在 Clash Verge 代理和 TUN 下不用加规则，详见 `docs/bench-checklist.md`。
- 支持任何 HID 操纵杆或手柄，有真实的手柄图、实时轴和按键、槽位排序与锁定。
- Robot 页显示链路质量、CPU、内存、磁盘、CAN 健康度、电源故障，以及电池、CPU、链路质量的历史曲线。
- 机器人控制台、错误消息和驾驶站事件集中在一处。每次连接都会写出可在 AdvantageScope 打开的 `.dslog` 和 `.wpilog`。
- 未连接、急停锁存、看门狗异常或全局停机监听未就绪时拒绝使能。Enable 和 Practice 都需要输入监控（Input Monitoring）权限；权限或监听器失效、进入 macOS 安全输入（Secure Event Input）时，立即失能并中止 Practice。
- 一个始终置顶的迷你驾驶站小窗、本机 WebUI `http://127.0.0.1:6768`，以及 `[ + ] + \` 使能组合键。
- 使能或 Practice 运行时，在其他应用或输入框中也可按 Space 急停、按主键盘或小键盘回车失能，未完成的输入不会被提交。
- 内置 roboRIO 模拟器，没有机器人也能走通整个流程。

## 下载

| 平台 | 下载 |
| --- | --- |
| macOS 14+（Apple Silicon 与 Intel） | `MatchSticks-DriverStaion-<版本>.dmg`，universal 版，在每个 Release 的 Assets 里 |
| Windows | 不提供。Windows 只参与自动化测试。 |
| Linux | 不提供。Linux 只参与自动化测试。 |

**不提供 Windows / Linux 版 App。** 下载后用同一 Release 里的 `SHA256SUMS` 校验。

## 安装

1. 打开 `.dmg`，把应用拖进 Applications。
2. macOS 15 及以后，在「系统设置 → 隐私与安全性」里点一次「仍要打开」。应用免费、未经公证。
3. 填队号，选 roboRIO 或 SystemCore，弹出本地网络权限时允许。找不到机器人先检查这个权限。
4. 打开「权限与帮助」，允许「输入监控」，再点「重新检测」。仍未就绪就退出并重开应用。只有自动化本机回环模拟探针可以豁免，手动连接模拟器也需要授权。

## 更新

应用启动时会连 GitHub 检查更新，并在后台下载。下载中显示蓝底白字百分比小胶囊；蓝色圆圈表示已就绪，点一下重启安装。机器人使能中、已连接或急停锁存时显示锁。通道（stable / beta）在设置里选。下载就绪时直接退出，会在退出时安装，不会自动重开。

v0.1.0-alpha.7 及更早版本无法验证新的更新签名。请手动安装一次 v0.1.0-beta.20261128.1 或更新版本，之后应用内更新恢复。

## 限制

- 不能用于正式比赛。
- 只有 macOS。
- 真机联调还在进行，手柄震动和 SystemCore 摄像头流等待台架验证。
- 全局停机键和使能门禁只经过自动化测试和本机模拟器验证。真实的「输入监控」授权、真实后台按键和真实机器人硬件尚未测试。
- 应用内更新对真实 GitHub 发布源还没在真实客户端上验证过。看不到更新就直接下载 `.dmg`。

## 隐私

所有东西都在你的 Mac 上运行。机器人连接、日志和录制文件不会离开这台电脑。每次使能还会在本地另存一份诊断记录，14 天后自动删除。设置里的「共享诊断数据」默认关闭；打开后，每次使能结束会把这份记录上传给开发者。记录里有队伍号和机器人 IP 地址，不含手柄输入和机器人程序输出。除此之外，只有更新检查会访问 GitHub。

## 语言

这份 README 和 Release 说明提供 English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית。应用本身只有简体中文和英文。

## 开发者

构建方法、分支模型、验证门禁和发版规则见 [docs/development.md](docs/development.md) 与 [docs/release-kit.md](docs/release-kit.md)。

## 许可

Apache-2.0，见 [LICENSE](LICENSE)。协议参考：[docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md)。与 FIRST、Apple 无关联。
