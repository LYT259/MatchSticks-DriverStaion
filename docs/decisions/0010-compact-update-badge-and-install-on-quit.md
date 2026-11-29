# ADR-0010：更新角标改为 ChatGPT Desktop 式静默胶囊，并补齐「退出即安装」

- 状态：已接受（Accepted）
- 日期：2026-11-29
- 决策：产品所有者（LYT259），经可交互演示（v1 → v7）逐项确认
- 编号核查：新建前检查本地全部分支与 `origin/*` 的 `docs/decisions/`，最大号为 `0009`（release 格式与文档语言）；`0010` 无人占用。
- 取代关系：ADR-0004 中「角标形态（圆形 → 点击展开胶囊 → 就绪）」一节由本 ADR 取代；ADR-0004 的渠道、可达性门控与网络路由决策不变。

## 背景

ADR-0004 定稿的更新角标是「圆形下载图标（外环随进度填充）→ 点击展开为胶囊显示进度条 + 百分比 → 就绪后点击重启安装」。产品所有者在真机上演示后提出：

1. 检查更新与后台下载都应完全静默，**不应在 UI 上有任何「检查中」「手动下载」的体现**；只有发现新版并开始下载后才出现进度指示。
2. 不需要展开 / 收起：下载中始终是一个**小胶囊，只显示百分比**（参考 ChatGPT Desktop 的更新方式），蓝底白字、不带进度条、不带图标。
3. 下载完成后不显示「重启更新」文字，而是一个**蓝色下载图标小圆**（箭头 + 底横）；**点一下就直接重启安装**，不需要第二下确认；下载未完成时点击无效。
4. 机器人已使能（或通信活跃 / 急停锁存）时，下载完成就**直接显示锁**，不显示下载按钮；条件解除后锁自动消失、恢复可点。
5. 下载完成但未点击就退出应用，再次打开必须已是新版本——即**退出即安装**。

核查现状：第 5 点此前**未实现**——`UpdateCenter` 在 `willInstallUpdateOnQuit` 中返回 `true` 接管了安装，但接管后保存的 handler 从未被调用；而该回调只属于 Sparkle 的「自动下载」驱动，本项目关闭了自动下载、走自定义 `SPUUserDriver`，就绪后不点击就退出时独立安装器并未被启动，下次启动只会重新显示就绪按钮。

## 决策

### 角标形态（`UpdateBadge` / `UpdateFlowModel`）

| 阶段 | 呈现 | 点击语义 |
|---|---|---|
| `idle` / `checking` / `failed` | **不显示**（检查静默；失败静默重试） | 忽略 |
| `downloading(p)` | 蓝底（`DSTheme.accent`）白字百分比小胶囊，只有「NN%」，高 20pt、字号 11.5、无进度条无图标 | 忽略（下载在后台自动进行） |
| `ready` 且安全门放行 | 20pt 蓝圆，白色 `arrow.down.to.line`（箭头 + 底横） | **一下 = 请求安装**，无第二下确认 |
| `ready` 且安全门阻断 | 同尺寸浅色圆 + 锁（`lock.fill`），tooltip 给出阻断原因 | 无效（`disabled`） |
| `installing` | 同尺寸浅蓝（`accentDim`）圆 + 同一图标 | 忽略 |

- **实时安全门**：锁形按 `gateStateProvider` 的**当前**状态求值（`UpdateFlowModel.gateBlockedNow`），而不是上次点击的记录；使能解除后角标自动变回下载图标。`requestRestart()` 的点击时刻现场求值与全组合矩阵不变。
- 展开态相关 API（`isExpanded` / `showsCapsule` / `.expansionToggled`）删除；`badgeTapped()` 只剩 `.installRequested` / `.ignored`。
- 配色仍只用 `DSTheme`；动画只用系统默认。

### 退出即安装（`UpdateCenter`）

- 监听 `NSApplication.willTerminateNotification`（正常退出：Cmd+Q、`NSApp.terminate`）。此时若 `flow.phase == .ready` 且安装回复尚未发出：置 `installingOnQuit = true`，`flow.beganInstalling()`，调用安装回复（`readyReply(.install)` 或接管的 `immediateInstallHandler`），并给 Sparkle 启动独立安装器留出 1.5 s。
- 该路径下 `updaterShouldRelaunchApplication` 返回 `false`：安装器只替换 bundle，**不自动重开**；用户下次打开即为新版本。点击安装路径照常重启进入新版本。
- **不走安全门**：进程本身正在结束，机器人侧看门狗随进程退出失能，安装不产生新的控制中断（与 ADR-0004 对「宿主进程死亡后安装器完成挂起安装」的风险判断一致）。
- 强退（SIGKILL）不经过该路径；Sparkle 下次启动会发现已下载的更新并重新呈现就绪按钮（既有行为）。

## 验证

- `scripts/test-ui.sh`：`UpdateBadgeBehaviorTests` 重写为新语义——检查静默、下载中点击忽略且不改进度 / 版本、就绪点击请求安装、实时安全门全分支（使能 / 通信 / 急停 / 解除）、无 provider 时点击仍保守阻断、胶囊与圆形尺寸、源码守卫（无进度条、`arrow.down.to.line`、无自造颜色 / 时长）。
- `scripts/test-update.sh` 新增 **Leg F**：旧版 9.9.8 下载就绪后全程不点击（断言存活期版本不变、无 AUTOTAP / 放行日志）→ `UPDATE_AUTOQUIT` 钩子就绪 3 s 后走 `NSApp.terminate` 正常退出 → 断言「应用退出：新版本已就绪，退出时安装」日志 → 磁盘 Info.plist 变为 9.9.9 → 断言无自动重启进程 → 手动重开即「更新组件就绪（当前版本 9.9.9）」且不再提示同一更新。
- Leg A–E 不变（点击安装路径、渠道过滤、离线重试、通信阻断仍按原契约通过）。

## 影响

- 用户可感知：检查 / 下载阶段零打扰；下载中只见一个小百分比胶囊；就绪后一下即重启；使能中显示锁、解除即恢复；没点就退出也不会丢更新。
- 文档：`docs/release-kit.md`「How to update」口径同步；ADR-0004 仅改状态说明、不改正文。
- 未改变：更新渠道（stable / beta）、可达性门控与非 Wi‑Fi 路由回退、安全门在**点击安装**路径的现场求值、签名与 appcast 规则。
