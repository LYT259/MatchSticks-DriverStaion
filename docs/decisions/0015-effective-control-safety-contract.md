# ADR-0015：统一最终控制态与生命周期失能契约

- 状态：已接受（Accepted）
- 日期：2026-12-04
- 决策：安全审计发现的控制缺口按本批修复要求收口
- 编号核查：新建前检查全分支 `docs/decisions/`，最大号为 `0014`；本条取 `0015`

## 背景

机器人侧 E-Stop 原先只禁用按钮，模型、快捷键和 Practice 自动使能仍可绕过。MRC 的 NT4 `ControlData` 又直接读取原始快照，绕过 `DSClient` 对 UDP 控制字的看门狗、失联、上层失能闩锁和绑卡失败裁剪。

正常退出与系统睡眠原先只收尾诊断记录，没有主动发出最终失能。Practice 计时器也可能在外部失能后继续跨阶段并再次请求使能。

## 决策

1. `SafetyGate.State` 增加 `remoteEstopReported: Bool = false`。远端急停直接拒绝使能；既有调用方和 `DSCoreFFI` 通过默认值保持兼容。
2. `DSClient.tickHook` 接收 `(DSClient.Snapshot, ControlWord)`。第二个参数是经过全部安全裁剪的最终控制字。异常期间仍发布失能，不再以“暂停 hook”作为安全降级。MRC 编码和 `CurrentOpMode` 清零都使用该控制字。
3. `DSClient.sendDisableNow()` 在控制队列上同步执行：对当前已连接目标发送 3 帧失能，保留 E-Stop、模式、站位和手柄数据，同时向 MRC hook 发布最终失能。未连接或已停止时不向搜索候选发送 UDP。
4. 退出和睡眠先完成操作员失能及 Practice 中止，再同步发送失能，最后收尾记录。Practice 自身的 `.automatic` 阶段失能仍是例外，不中止练习。
5. 操作员切模式先失能；使能或 Practice 期间的 OpMode、站位、槽位、危险连接设置与维护操作由模型拒绝，UI 只补充提示和禁用状态。

## 验证

- `Tests/DSCoreTests` 覆盖远端急停、主线程冻结、失联、绑卡失败、陈旧使能快照和同步 3 帧失能抓包。
- `Tests/MatchSticksDriverStaionUITests` 覆盖模式/OpMode、拔线首帧、Practice 四类中断、运行态配置锁、MRC 动态切换及退出/睡眠顺序。
- `scripts/test-e2e.sh` 用本机模拟器在使能中调用 `NSApp.terminate`，解析 `.dsrec` 末尾的失能控制包。
- 真机 NI roboRIO 的 restartCode / Reboot 解锁差异仍列入 `docs/bench-checklist.md`，未实测前不宣称结果。
