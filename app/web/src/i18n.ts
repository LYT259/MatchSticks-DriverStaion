// UI language, with the rule LanguageManager uses in DSCore: follow the system (zh* → Chinese,
// anything else → English) unless the user picks one in Settings. Chinese text is the lookup key; the
// English column is what the SwiftUI app shows (Sources/DSCore/Resources/en.lproj/Localizable.strings).
import { useSyncExternalStore } from "react";

export type LanguageMode = "system" | "chinese" | "english";
export type AppLanguage = "chinese" | "english";

const ENGLISH: Record<string, string> = {
  "驾驶": "Drive",
  "连接": "Connection",
  "手柄": "Joysticks",
  "机器人": "Robot",
  "摄像头": "Camera",
  "控制台": "Console",
  "权限与帮助": "Permissions & Help",
  "设置": "Settings",
  "操作": "Operate",
  "监测": "Monitor",
  "尚未设置队伍": "No team set",
  "仅供练习与调试": "Practice & debugging only",
  "迷你驾驶台": "Mini Driver Station",
  "切换到迷你驾驶台；主窗口将隐藏，关闭迷你窗口即可返回。": "Switch to the mini driver station; the main window hides and returns when the mini window closes.",
  "在默认浏览器中打开 MatchSticks Driver Station 的 GitHub 仓库页面": "Opens the MatchSticks Driver Station repository on GitHub in your default browser",
  "机器人状态": "Robot Status",
  "通信": "Comms",
  "程序": "Code",
  "机器人电池": "Robot Battery",
  "未连接机器人": "No Robot Connection",
  "急停已锁定": "E-Stop Latched",
  "控制已冻结": "Controls Frozen",
  "电池欠压": "Battery Brownout",
  "机器人程序启动中": "Robot Code Starting",
  "等待机器人使能": "Waiting for Robot to Enable",
  "等待机器人失能": "Waiting for Robot to Disable",
  "已失能": "Disabled",
  "已使能 · %@": "Enabled · %@",
  "已检测到": "Detected",
  "未检测到": "Not detected",
  "%@：%@": "%@: %@",
  "使能": "Enable",
  "失能": "Disable",
  "急停": "E-Stop",
  "运行时间": "Run Time",
  "复位急停": "Reset E-Stop",
  "先在「连接」页配置机器人。": "Configure the robot on the Connection page first.",
  "运行中。按 Return 失能，按空格急停。": "Running. Press Return to disable, Space for E-Stop.",
  "急停已锁定；复位将请求重启机器人程序。": "E-Stop is latched; resetting requests a robot code restart.",
  "机器人仍报告急停；请在机器人页检查，或在驾驶页重启机器人程序。": "The robot still reports E-Stop; check the Robot page or restart robot code from the Drive page.",
  "界面心跳异常，使能输出已冻结。": "UI heartbeat lost; enable output is frozen.",
  "机器人仍报告急停，使能不可用；等待复位生效或到驾驶页重启机器人程序。": "The robot still reports E-Stop; Enable is unavailable. Wait for the reset to take effect or restart robot code from the Drive page.",
  "使能机器人（需已连接且无急停）": "Enable the robot (requires connection and no E-Stop)",
  "请求重启机器人程序以解除急停锁存。快捷键：Esc + I。": "Requests a robot code restart to clear the E-Stop latch. Shortcut: Esc + I.",
  "驾驶模式": "Drive Mode",
  "遥控": "Teleoperated",
  "自动": "Autonomous",
  "测试": "Test",
  "联盟站位": "Alliance Station",
  "蓝方": "Blue Alliance",
  "红方": "Red Alliance",
  "红 1": "Red 1",
  "红 2": "Red 2",
  "红 3": "Red 3",
  "蓝 1": "Blue 1",
  "蓝 2": "Blue 2",
  "蓝 3": "Blue 3",
  "机器人维护": "Robot Maintenance",
  "重启会中断控制。请先确认机器人已失能。": "Restarts interrupt control. Confirm the robot is disabled first.",
  "重启机器人程序": "Restart Robot Code",
  "重启控制器": "Restart Controller",
  "练习赛": "Practice Match",
  "自动阶段": "Autonomous",
  "开始练习赛": "Start Practice Match",
  "比赛时间线": "Match Timeline",
  "应用官方时序": "Apply Official Timing",
  "确认重启机器人控制器？": "Restart robot controller?",
  "机器人将暂时断开连接。请确认当前已失能。": "The robot disconnects for a moment. Make sure it is disabled first.",
  "确认重启机器人程序？": "Restart robot code?",
  "重启会中断当前程序。请先确认机器人已失能。": "Restarting interrupts the running program. Confirm the robot is disabled first.",
  "连接机器人": "Connect Robot",
  "已连接": "Connected",
  "正在寻找机器人": "Searching for Robot",
  "尚未连接": "Not Connected",
  "机器人类型": "Robot Type",
  "队伍号或 IP 地址": "Team Number or IP Address",
  "例如 1234 或 10.12.34.2": "e.g. 1234 or 10.12.34.2",
  "Radio IP（可选）": "Radio IP (optional)",
  "留空自动：10.T.E.1": "Leave blank for automatic 10.T.E.1",
  "先失能并结束练习，再更改连接目标。": "Disable and finish practice before changing the connection target.",
  "尚未应用；修改会保留到应用或还原": "Not applied yet; edits are kept until Apply or Revert",
  "还原": "Revert",
  "应用连接设置": "Apply Connection Settings",
  "仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。": "For practice and testing only; third-party Driver Stations are not for official matches.",
  "Cudy TR1200 教程配置时留空 Radio IP：自动探测 10.T.E.1，roboRIO 由 IP/MAC binding 使用 10.T.E.2。": "For the Cudy TR1200 tutorial, leave Radio IP blank: the DS probes 10.T.E.1 and roboRIO uses 10.T.E.2 via IP/MAC binding.",
  "取消": "Cancel",
  "重启程序": "Restart Code",
  "选择程序": "Select program",
  "SystemCore 程序": "SystemCore Program",
  "操作结果：%@": "Result: %@",
  "已应用连接设置，正在寻找机器人。": "Connection settings applied; searching for the robot.",
  "队伍号须为非负整数，IP 须为 IPv4（如 10.12.34.2）。": "Team number must be a non-negative integer; the IP must be IPv4 (e.g. 10.12.34.2).",
  "Radio IP 须为 IPv4 地址。": "Radio IP must be an IPv4 address.",
  "应用失败（代码 %d）": "Apply failed (code %d)",
  "内置 roboRIO 模拟器": "Built-in roboRIO Simulator",
  "模拟器启动按钮在随包分发模拟器后接入；可先手动运行模拟器并填 127.0.0.1 连接。": "The simulator start button arrives with the bundled simulator; for now run the simulator yourself and connect to 127.0.0.1.",
  "此页按现有 SwiftUI 界面逐页移植中，尚未接入。当前原型已可从「连接」页配置并连接机器人。": "This page is still being ported from the SwiftUI app. The prototype can already configure and connect the robot from the Connection page.",
  "主导航": "Main navigation",
  "安全控制": "Safety Controls",
};

export function resolveLanguage(preferred: readonly string[]): AppLanguage {
  const first = preferred[0]?.toLowerCase();
  return first !== undefined && first.startsWith("zh") ? "chinese" : "english";
}

const systemLanguage = resolveLanguage(
  typeof navigator === "undefined" ? [] : navigator.languages.length > 0 ? navigator.languages : [navigator.language],
);
let mode: LanguageMode = "system";
const subscribers = new Set<() => void>();

export function language(): AppLanguage {
  return mode === "system" ? systemLanguage : mode;
}

export function setLanguageMode(next: LanguageMode): void {
  if (next === mode) return;
  mode = next;
  subscribers.forEach((notify) => notify());
}

/** Re-renders the caller whenever the language changes. */
export function useLanguage(): AppLanguage {
  return useSyncExternalStore(
    (notify) => { subscribers.add(notify); return () => { subscribers.delete(notify); }; },
    language,
  );
}

/** `key` is the Chinese text; English comes from the table above. */
export function t(key: string): string {
  return language() === "english" ? ENGLISH[key] ?? key : key;
}

/** Same as `t`, then fills `%@` / `%d` placeholders in order. */
export function tf(key: string, ...args: (string | number)[]): string {
  let index = 0;
  return t(key).replace(/%@|%d/g, () => String(args[index++]));
}
