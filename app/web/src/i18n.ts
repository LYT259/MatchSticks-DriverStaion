// UI strings. Chinese source strings are the keys (same convention as the SwiftUI app's
// en.lproj table); the English table is used when the system language is not Chinese.
const en: Record<string, string> = {
  // navigation
  "驾驶": "Drive",
  "联机练习赛": "Multiplayer Practice",
  "连接": "Connection",
  "手柄": "Joysticks",
  "Mac": "Mac",
  "机器人": "Robot",
  "摄像头": "Camera",
  "控制台": "Console",
  "权限与帮助": "Permissions & Help",
  "设置": "Settings",
  "操作": "Operation",
  "监测": "Monitoring",
  "扩展": "Extensions",
  "尚未设置队伍": "No team set",
  "仅供练习与调试": "Practice and debugging only",
  // status bar
  "机器人状态": "Robot Status",
  "通信": "Comms",
  "程序": "Code",
  "机器人电池": "Robot Battery",
  "急停已锁定": "E-Stop Latched",
  "控制已冻结": "Controls Frozen",
  "未连接机器人": "Not Connected",
  "电池欠压": "Brownout",
  "机器人程序启动中": "Robot Code Starting",
  "等待机器人使能": "Waiting for Robot to Enable",
  "等待机器人失能": "Waiting for Robot to Disable",
  "已失能": "Disabled",
  "已使能 · %@": "Enabled · %@",
  "%@：%@": "%@: %@",
  "已使能 · 遥控": "Enabled · Teleop",
  "已使能 · 自动": "Enabled · Autonomous",
  "已使能 · 测试": "Enabled · Test",
  // safety bar
  "安全控制": "Safety Controls",
  "已检测到": "detected",
  "未检测到": "not detected",
  "运行时间": "Run Time",
  "使能": "Enable",
  "失能": "Disable",
  "急停": "E-Stop",
  "复位急停": "Reset E-Stop",
  "急停已锁定；复位将请求重启机器人程序。": "E-Stop is latched; resetting requests a robot code restart.",
  "机器人仍报告急停；请在机器人页检查，或在驾驶页重启机器人程序。": "The robot still reports E-Stop; check the Robot page or restart robot code from the Drive page.",
  "机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。": "The robot still reports E-Stop. Restart robot code, or reboot the roboRIO controller (Reboot) to clear the E-Stop latch.",
  "界面心跳异常，使能输出已冻结。": "UI heartbeat abnormal; enable output is frozen.",
  "先在「连接」页配置机器人。": "Configure the robot on the Connection page first.",
  "运行中。按 Return 失能，按空格急停。": "Running. Press Return to disable, Space to E-Stop.",
  "运行中。全局停机监听未就绪，请使用界面按钮失能或急停。": "Running. Global stop monitoring is unavailable; use the on-screen buttons to disable or E-Stop.",
  "全局急停监听未就绪。请在「权限与帮助」开启输入监控并重新检测。": "Global E-Stop is unavailable. Open Permissions & Help, allow Input Monitoring, and check again.",
  "macOS 安全输入正在阻止全局停机键。请退出密码输入或关闭终端的安全键盘输入，然后重新检测。": "macOS Secure Event Input is blocking global stop keys. Leave the password field or turn off Secure Keyboard Entry in Terminal, then check again.",
  "当前桌面环境不支持全局停机键监听（例如 Wayland），无法使能真实机器人。": "This desktop session does not support global stop key monitoring (such as Wayland); enabling a real robot is blocked.",
  "全局停机键监听器未运行，无法使能机器人。请到「权限与帮助」查看状态，必要时退出并重新打开应用。": "The global stop key listener is not running; enabling the robot is blocked. Check Permissions & Help, and reopen the app if needed.",
  "全局急停监听尚未就绪，暂不能使能机器人。请到「权限与帮助」查看状态。": "Global E-Stop monitoring is not ready yet; enabling the robot is blocked. Check Permissions & Help.",
  "切换模式时已先失能；请确认新模式后再重新使能。": "Disabled first when switching mode; confirm the new mode and enable again.",
  "正在应用连接配置，请稍后再使能。": "Applying connection settings; try enabling again shortly.",
  "Practice 进行中": "Practice in progress",
  "机器人已使能，请先失能后再开始练习赛。": "Disable the robot before starting a Practice Match.",
  "当前不满足使能条件。": "Enable conditions are not met.",
  "拒绝使能：%@": "Enable denied: %@",
  "上次使能被拒：%@": "Last enable refused: %@",
  "机器人报告急停": "Robot reported E-Stop",
  "界面心跳异常": "UI heartbeat abnormal",
  "全局急停监听未就绪": "Global E-Stop unavailable",
  "机器人已使能": "Robot is enabled",
  "正在应用连接配置": "Applying connection settings",
  "切换模式时已先失能": "Disabled when switching mode",
  "已准备联机练习赛": "Ready for multiplayer practice",
  "联机赛进行中": "Room match active",
  "不在房间内": "Not in a room",
  "房主失联": "Host unreachable",
  "房间不在大厅": "Room is not in the lobby",
  "已准备联机练习赛，控制权已交由联机时间表；取消准备后可手动控制。": "Ready for multiplayer practice; control is handed to the room timeline. Cancel ready to resume manual control.",
  "联机赛进行中（或武装倒数中），相关控制已锁定。": "A room match is armed or running; controls are locked.",
  "当前不在任何房间内。": "Not currently in a room.",
  "房主失联，暂时无法发送房间命令。": "Host is unreachable; cannot send room commands.",
  "当前房间不在大厅，无法执行此操作。": "Room is not in the lobby.",
  "联机赛进行中，模式、站位与维护操作已锁定。": "Room match active: drive mode, alliance station, and maintenance controls are locked.",
  "联机赛进行中，无法更改连接目标。": "Room match active: connection target cannot be changed.",
  "前往联机练习赛": "Open Multiplayer Practice",
  "使能机器人（需已连接、无急停、停机键可用）。": "Enable the robot (requires a connection, no E-Stop, and the global stop key ready).",
  "失能机器人": "Disable the robot",
  "急停。已连接时随时生效。": "E-Stop. Works at any time while connected.",
  "急停已锁定；请使用旁边的「复位急停」。": "E-Stop is latched; use the Reset E-Stop button next to it.",
  "先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。快捷键：Esc + I。": "Requests a robot code restart first. If the E-Stop latch remains, reboot the roboRIO controller (Reboot). Shortcut: Esc + I.",
  "先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。": "Requests a robot code restart first. If the E-Stop latch remains, reboot the roboRIO controller (Reboot).",
  "回环探针豁免中": "Loopback probe exemption active",
  "当前处于回环探针会话，已豁免全局停机门禁（仅限本机模拟器）。": "Loopback probe session active: global stop gate is exempted (local simulator only).",
  "系统生命周期监视不可用：睡眠 / 锁屏不会自动失能。": "System lifecycle monitor unavailable: outputs will not auto-disable on sleep or screen lock.",
  // operation page
  "驾驶模式": "Drive Mode",
  "遥控": "Teleop",
  "自动": "Autonomous",
  "测试": "Test",
  "联盟站位": "Alliance Station",
  "蓝方": "Blue",
  "红方": "Red",
  "蓝 1": "Blue 1",
  "蓝 2": "Blue 2",
  "蓝 3": "Blue 3",
  "红 1": "Red 1",
  "红 2": "Red 2",
  "红 3": "Red 3",
  "机器人维护": "Robot Maintenance",
  "重启会中断控制。请先确认机器人已失能。": "Restarting interrupts control. Make sure the robot is disabled first.",
  "重启机器人程序": "Restart Robot Code",
  "重启控制器": "Restart Controller",
  "练习赛": "Practice Match",
  "比赛时间线": "Match Timeline",
  "练习赛功能将在后续阶段迁入。": "Practice match features move over in a later phase.",
  "确认重启机器人控制器？": "Restart the robot controller?",
  "机器人将暂时断开连接。请确认当前已失能。": "The robot disconnects temporarily. Make sure it is disabled.",
  "确认重启机器人程序？": "Restart robot code?",
  "重启会中断当前程序。请先确认机器人已失能。": "Restarting interrupts the running program. Make sure the robot is disabled first.",
  "取消": "Cancel",
  "本页将在后续阶段迁入。": "This page moves over in a later phase.",
  "连接机器人": "Connect to Robot",
  "已连接": "Connected",
  "正在寻找机器人": "Searching for robot",
  "尚未连接": "Not connected yet",
  "控制环运行中": "Control loop running",
  "控制环未启动": "Control loop not started",
  "机器人类型": "Robot type",
  "SystemCore · 实验性": "SystemCore · experimental",
  "队伍号或 IP 地址": "Team number or IP address",
  "例如 1234 或 10.12.34.2": "e.g. 1234 or 10.12.34.2",
  "请输入非负队伍号或有效的 IPv4 地址；队伍号 0 表示仅 USB。": "Enter a non-negative team number or a valid IPv4 address; team 0 means USB only.",
  "先失能并结束练习，再更改连接目标。": "Disable and end practice before changing the connection target.",
  "尚未应用；修改会保留到应用或还原": "Not applied yet; edits stay until you apply or revert",
  "还原": "Revert",
  "应用连接设置": "Apply connection settings",
  "已应用连接设置，正在寻找机器人。": "Connection settings applied, searching for the robot.",
  "操作失败": "Operation failed",
  "没有机器人？先试用模拟器": "No robot? Try the simulator",
  "内置模拟器将在后续阶段作为随包组件接入。": "The bundled simulator arrives as a sidecar in a later phase.",
  "仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。": "Practice and testing only; third-party driver stations are not for official competitions.",
};

const contextualEn: Record<string, Record<string, string>> = Object.create(null);
contextualEn.nav = Object.assign(Object.create(null), { "本机": "Host" });

/** Pages add their own English strings at module load (keeps page work out of this shared table). */
export function registerTranslations(table: Record<string, string>): void {
  for (const [key, value] of Object.entries(table)) if (!(key in en)) en[key] = value;
}

/**
 * Registers context-scoped English overrides for Chinese source strings whose English
 * wording differs by UI role (for example, 拒绝 -> Reject vs Denied, 未连接 -> Disconnected vs Not Connected),
 * avoiding internal disambiguation suffixes in the Chinese UI.
 */
export function registerContextualTranslations(context: string, table: Record<string, string>): void {
  const bucket = contextualEn[context] ?? (contextualEn[context] = Object.create(null));
  for (const [key, value] of Object.entries(table)) if (!(key in bucket)) bucket[key] = value;
}

let forcedChinese: boolean | null = null;
const systemChinese = typeof navigator !== "undefined" && /^zh\b/i.test(navigator.language);
/** Reference mode pins the language so captures match the SwiftUI reference set. */
export function forceLanguage(lang: "zh" | "en" | null): void { forcedChinese = lang === null ? null : lang === "zh"; }

export function isChinese(): boolean { return forcedChinese ?? systemChinese; }

/** 页面语言：决定 WebKit 给汉字等选哪个回退字体（与 SwiftUI 的中文界面一致，用简体中文字体）。 */
export function applyDocumentLanguage(): void {
  if (typeof document !== "undefined") document.documentElement.lang = isChinese() ? "zh-Hans" : "en";
}

export function hasCJK(text: string): boolean {
  return /[\u2e80-\u9fff\uf900-\ufaff\uff00-\uffef]/.test(text);
}

export function t(source: string, context?: string): string {
  const chinese = forcedChinese ?? systemChinese;
  if (chinese) return source;
  if (context) {
    const scoped = contextualEn[context]?.[source];
    if (scoped !== undefined) return scoped;
  }
  return en[source] ?? source;
}

export function format(source: string, ...args: (string | number)[]): string {
  let i = 0;
  return t(source).replace(/%[@d]/g, () => String(args[i++]));
}
