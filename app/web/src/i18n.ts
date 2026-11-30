// UI strings. Chinese source strings are the keys (same convention as the SwiftUI app's
// en.lproj table); the English table is used when the system language is not Chinese.
const en: Record<string, string> = {
  // navigation
  "驾驶": "Drive",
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
  "界面心跳异常，使能输出已冻结。": "UI heartbeat lost — enable output is frozen.",
  "先在「连接」页配置机器人。": "Configure the robot on the Connection page first.",
  "运行中。按 Return 失能，按空格急停。": "Running. Press Return to disable, Space to E-Stop.",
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

/** Pages add their own English strings at module load (keeps page work out of this shared table). */
export function registerTranslations(table: Record<string, string>): void {
  for (const [key, value] of Object.entries(table)) if (!(key in en)) en[key] = value;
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

export function t(source: string): string {
  const chinese = forcedChinese ?? systemChinese;
  if (chinese) return source;
  return en[source] ?? source;
}

export function format(source: string, ...args: (string | number)[]): string {
  let i = 0;
  return t(source).replace(/%[@d]/g, () => String(args[i++]));
}
