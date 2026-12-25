# ADR-0029：ad-hoc 签名的外层 Designated Requirement 固定为 bundle identifier

- 状态：已接受
- 日期：2026-12-25
- 关联：#524

## 背景

打包脚本原来只执行 `codesign --force --deep -s -`。ad-hoc 默认 Designated Requirement 是两个 `cdhash`，每次构建哈希都不同，而 bundle ID 与安装路径保持不变。换包或覆盖安装后，macOS TCC 输入监控记录里存的 `csreq` 仍是旧构建的 `cdhash`。

实测系统日志显示：`tccd` 中 `auth_value` 已是允许，但 `SecStaticCodeCheckValidity` 用旧 `csreq` 校验当前二进制返回 `-67050`，最终返回 `auth_value=0, auth_reason=5`。`CGPreflightListenEventAccess()` 因此为 `false`，`ShortcutManager` 判全局急停监听未就绪并锁住使能与 Practice。在系统设置里关开开关只更新 `auth_value`，不刷新旧 `csreq`；而记录已为允许时 `CGRequestListenEventAccess()` 也不会再弹窗。

在 macOS 27 上还有一层行为差异：`CGRequestListenEventAccess()` 请求会被 `universalAccessAuthWarn` 接管。没有 `com.apple.developer.assistive-technology` entitlement 的应用在该路径下实测记录为 `phase=notEntitled`，随后被直接写成 `Denied`，不弹出可交互的系统授权窗口；系统设置输入监控列表里的手动开关仍可对普通应用生效。免费 ad-hoc 分发也无法使用 `com.apple.developer.assistive-technology` entitlement。本机钥匙串里的 Apple Development 证书 CN 含个人邮箱，不应签进公开包，也不适合多机开发。

## 决定

### 打包签名

新增 `scripts/sign-app.sh`，`scripts/build-app.sh` 与 `scripts/test-update.sh` 统一调用：

1. 先 `codesign --force --deep -s -` 签所有嵌套可执行文件与框架，各自保留默认 DR。
2. 再不 `--deep` 仅重签外层 `.app`：`codesign --force -s - --identifier "$BUNDLE_ID" -r="designated => identifier \"$BUNDLE_ID\""`，其中 `BUNDLE_ID` 读自包内 `Info.plist`。
3. 执行 `codesign --verify --deep --strict` 并断言外层 DR 恰为 `designated => identifier "$BUNDLE_ID"`，不含 `cdhash`。

### 权限请求与界面说明

`ShortcutManager.requestPermissionWithRecovery(requestAccess:)` 的行为（`CGRequestListenEventAccess()` 只作为参数由权限页按钮闭包传入，轮询方法拿不到它，后台无法自动发起权限请求）：

1. 先失效权限预检缓存并做 `refresh()`；已授权则直接结束，绝不调用 `requestAccess` 去触碰已有授权记录。
2. 未授权时只调用一次 `requestAccess`（兼容仍弹原生授权框的系统版本）。若因此获得权限，直接恢复监听并返回。
3. 仍未授予则打开系统设置输入监控页，并启动最长 120 秒、间隔 0.5 秒的轮询：每次先失效预检缓存再读权限，获得权限即 `refresh()` 安装事件监听并停止轮询；超时、`uninstall()` 或再次点击按钮时停止旧轮询。轮询不阻塞主线程，也绝不自动使能机器人。

底部横幅与 Practice 门禁说明统一走 `globalStopUnavailableExplanation`：`.tapUnavailable` 显示监听器未启动的真实提示，不再混同为请开启输入监控；权限页说明文案同步改为自动检测和旧记录清理（`−` 移除后重加）方法。

## 安全权衡与边界

固定为 `identifier` 后，同 bundle ID 的 ad-hoc 二进制在 `csreq` 层面可互相满足要求。相比 `cdhash` 绑定，放弃了「二进制被替换后旧授权自动失效」这一层保护。换取的是用户在系统设置手动授予的输入监控权限不再因每次换包而静默失效。

这条权衡不改变使能安全门：事件监听只负责接收全局停机键。机器人使能仍由 `SafetyGate`、真实连接状态、心跳看门狗、本地/远端急停门禁独立裁决；监听未就绪时 `globalEstopReady` 为 `false`，一切 fail-closed。权限恢复流程本身也从不调用使能。

不使用 Apple Development 证书，不引入 `com.apple.developer.assistive-technology` entitlement，也不自动清除其他应用的 TCC 记录。

## 升级兼容说明

已经持有旧构建 `csreq` 残留行的用户升级到本包后，旧 `csreq` 仍是旧 `cdhash`，不会随 DR 修改自动改写。首次授权时按权限页提示在系统设置选中本应用点 `−` 移除再重新添加开启即可；也可以在退出应用后执行 `tccutil reset ListenEvent org.ghfrc.driverstation` 再授权一次。完成这一次清理后，后续构建与替换都共用 `identifier` DR，不再需要重复授权。
