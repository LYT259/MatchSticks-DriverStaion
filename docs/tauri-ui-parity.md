# Tauri 界面像素对照（与 SwiftUI 版逐像素一致）

Tauri 前端（`app/web`）要和现有 SwiftUI 界面在 Mac 上看起来一模一样。验收方式：同一页面、同一状态、同一深浅色，
SwiftUI 版和 Tauri 版各截一张 1100×720@2x 的图，逐像素比较。

## 基准图

`.build/ui-reference/<page>-<state>-<light|dark>@2x.png`，10 页（`operation` / `ai` / `setup` / `joysticks` / `mac` / `robot` / `camera` / `messages` / `permissions` / `settings`）× 5 状态 × 2 外观共 100 张，
由 `Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift` 用真实 `RootView` 离屏渲染；联机练习房间（`room`）另以预览场景与专项测试验证。

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/test-ui.sh --ui-reference .build/ui-reference
UI_REFERENCE_FILTER=operation-disconnected DEVELOPER_DIR=... bash scripts/test-ui.sh --ui-reference .build/ui-reference   # 只渲染名字以此开头的
```

SwiftUI 源码（`Sources/MatchSticksDriverStaion/Views/`）是唯一的真相；基准图用来看它实际画成什么样。
5 个状态（disconnected / connected / enabled / estop / practice）都是静态的：没有手柄、没有采样数据、没有消息。
所以基准图里是空状态、占位和默认设置值。移植时先把这些状态做到一致，有数据时的布局照 SwiftUI 源码写，没法逐像素验，说明即可。

## 量图工具

```bash
MDS_VITE_PORT=5181 scripts/ui-page-check.sh <page> <state> [light|dark]
```

不启动 Tauri：用 WKWebView 直接给 Vite 开发页截图（和 Tauri 窗口同一个引擎），
输出整图差异比例和内容区统计，截图在 `.build/ui-snap/`，红色标记差异点的图在 `.build/ui-snap-diff/`。
并行时每个任务用自己的端口（5181 起）。约 10 秒一次。

更细的测量用 `.build/ui-probe`（源码 `scripts/ui-probe.swift`，坐标都是逻辑点）：

```bash
.build/ui-probe rows <图> <x> <y> <w> <h> [--tol N]   # 区域内「有内容的横行」范围（y 起…止 + x 范围）
.build/ui-probe cols <图> <x> <y> <w> <h>             # 同理按列
.build/ui-probe px   <图> <x> <y> [<x> <y> …]         # 取色
.build/ui-probe stat <基准图> <对照图> <x> <y> <w> <h> [ox oy]   # 两图同区域的差值统计（>24 的像素数越少越好）
UI_PROBE_SHIFT=1 …   # 顺带找最佳整数像素位移；UI_PROBE_ROWS=40 … 逐行最大差
.build/ui-probe stamp <基准图> <符号@2x.png> <x> <y> <w> <h> <#rrggbb>   # 验证导出的 SF Symbol 与 SwiftUI 一致
```

看局部细节：用图片查看工具按 `region` 裁剪基准图 / 截图（原图像素 = 逻辑点 × 2）。

深色模式的基准图经过显示器色彩配置转换，平坦色块会有 ≤16 的固定偏差，看 `stat` 里 `>24` 和 `>48` 的数；
浅色模式可以看 `>8`。

典型循环：在基准图上量出某个元素的行 / 列范围 → 写样式 → 截图 → 在截图的同一区域再量一遍 → 位置差 ≤ 0.5pt、
`stat` 里 >24 的像素只剩文字边缘噪声，就算过。

最终验收（合并前）用真实窗口再跑一遍：`scripts/ui-reference-capture.sh .build/ui-tauri`（同一时间只能跑一个），
然后 `.build/ui-diff .build/ui-reference .build/ui-tauri .build/ui-diff-out 24`。

## 已经标定好的规则

**文字**：不要加 `-webkit-font-smoothing`，默认的平滑方式和 SwiftUI 逐像素一致。字号用 `ui.css` 里的 `.fsN` 类
（行高是 SwiftUI 对该字号的行高，带把基线挪到 SwiftUI 位置的亚像素偏移）。SwiftUI 行高：< 20pt 时 `ceil(1.195 × 字号)`，
22pt → 26。已验证：10→13、11→14、12→15、14→17、19→23、22→26。新字号先用公式，量了再调。

**中文**：字体栈里不要写 PingFang，让 `-apple-system` 自己回退（和 SwiftUI 用同一套系统界面字体）。
≥ 20px 的中文标题加 `.cjk-tight`（系统字体在大字号下字宽 0.952em，浏览器回退的是 1em）。

**边框**：SwiftUI 的 `strokeBorder` 画在框内、不占布局。CSS 用 `.hairline`（内阴影 1px），不要用会占位的 `border`。

**图标**：`<Symbol name size weight />`（`src/symbols/Symbol.tsx`），按文字颜色着色。
用到的符号写进你页面的 `pages/<page>.symbols.txt`（每行 `名字 字号 字重`），再跑
`swift scripts/export-sf-symbols.swift app/web/src/assets/symbols`。

**颜色**：`tokens.css` 里的 `--canvas/--surface/--sidebar/--card/--button/--button-hover/--hover/--line/--text-primary/--text-secondary/--accent/--accent-dim/--segment-track/--segment-selected/--success/--warning/--danger`，
分割线 `--separator`，SwiftUI 的 `Color.secondary` 文字是 `--label-secondary`。系统蓝 / 橙 / 红就是 accent / warning / danger。

**公共控件**（`ui.css`）：`.panel`（DSPanel：内边距 16、圆角 10、标题 13/semibold、副标题 12、内容间距 14）、
`.btn`（DSActionStyle：12/medium、内边距 5×11、最小高 30、圆角 7；`.tinted.success/.danger` 是实色 + 白字；禁用 0.4 透明度）、
`.seg`（DSSegmentedControl：轨道内边距 2、间距 2、圆角 8、最小高 32；段 12/medium、内边距 3×10、最小高 26、圆角 5；
选中白底 + `0 1px 1px rgba(0,0,0,.12)`；`--seg-color` 时选中段用该色 + 白字）。
不够用就在你页面的 CSS 里按 SwiftUI 源码补，别改公共文件。

**布局**：`HStack` / `VStack` 用 flex + `gap`；`Spacer()` 用 `flex: 1`；`.frame(minWidth:)` 用 `min-width`。
滚动区是 `.main-content`（已经是 `overflow: auto`）。按钮保持箭头光标（全局已设）。

## 并行分工时的约定

- 只改自己页面的文件：`pages/<Name>Page.tsx`、`pages/<name>.css`、`pages/<name>.symbols.txt`。
  公共文件（`shell/`、`styles/`、`i18n.ts`、`core.ts`、`status.ts`、`reference.ts`、`App.tsx`、脚本）不要动；需要改就在汇报里说明。
- 英文文案用 `registerTranslations({ "中文": "English" })` 写在自己页面文件里；界面文字一律 `t("中文")`。
- 不要跑 `scripts/ui-reference-capture.sh`（要占用 Tauri 窗口），不要 commit / push。
- 行为：能接到核心的用 `core.ts` 里的 API（`core.setControl / configure / start / …`）；
  核心没有的能力（比如启动模拟器、读摄像头、改系统权限）只做界面和本地状态，并在汇报里列出来，不要臆造后端行为。

## 当前进度

Tauri 前端已覆盖与 SwiftUI 对应的全部 11 页（含联机练习房间 `room` 与 AI 控制监控 `ai`），并已接通安全对等门禁（ADR-0021）、联机练习房间桥接（ADR-0024）与桌面 AI 宿主控制（ADR-0025）。
日常无窗口检查入口为 `bash scripts/test-tauri-shell.sh --offscreen-only`（Rust 回归 + 注入脚本 + 前端渲染/安全断言），完整壳层验证入口为 `bash scripts/test-tauri-shell.sh`（含真实 WKWebView `core`/`robot` 冒烟与严格 CSP 校验）。
Windows / Linux 真实桌面端到端验收、自动更新器与安装包对外分发尚未放行，在真机与跨平台门禁清零前不对外宣称提供 Windows / Linux 版应用。
