// Derived UI state — port of DSModel.uiStatus / uiStatusColor / enableExplanation (DSStyle.swift).
import { format, t } from "./i18n";
import type { CoreStatus } from "./core";

export type Tone = "danger" | "warning" | "success" | "secondary" | "primary";

export interface Derived {
  team: number;
  connected: boolean;
  robotEnabled: boolean;
  remoteEstopReported: boolean;
  statusText: string;
  statusTone: Tone;
  statusSymbol: string;
  batteryText: string;
  batteryTone: Tone;
  canEnable: boolean;
  explanation: string;
}

// Indexed by NIMode raw value: 0 teleoperated, 1 test, 2 autonomous.
const MODE_NAMES = ["遥控", "测试", "自动"];

export function derive(s: CoreStatus): Derived {
  const connected = s.commState === "connected";
  const robotEnabled = s.robot.enabled ?? false;
  const robotEstop = s.robot.estop ?? false;
  const remoteEstopReported = connected && robotEstop && !s.estopLatched;

  let statusText = t("已失能");
  let statusTone: Tone = "secondary";
  let statusSymbol = "circle.inset.filled";
  if (s.estopLatched || robotEstop) {
    statusText = t("急停已锁定"); statusTone = "danger"; statusSymbol = "exclamationmark.octagon.fill";
  } else if (s.watchdogTripped) {
    statusText = t("控制已冻结"); statusTone = "warning"; statusSymbol = "exclamationmark.triangle.fill";
  } else if (!connected) {
    statusText = t("未连接机器人"); statusTone = "secondary"; statusSymbol = "antenna.radiowaves.left.and.right.slash";
  } else if (s.robot.brownout) {
    statusText = t("电池欠压"); statusTone = "danger"; statusSymbol = "circle.inset.filled";
  } else if (s.robot.codeStarting) {
    statusText = t("机器人程序启动中"); statusTone = "primary"; statusSymbol = "circle.inset.filled";
  } else if (s.enabled && !robotEnabled) {
    statusText = t("等待机器人使能"); statusTone = "warning"; statusSymbol = "circle.inset.filled";
  } else if (!s.enabled && robotEnabled) {
    statusText = t("等待机器人失能"); statusTone = "warning"; statusSymbol = "circle.inset.filled";
  } else if (robotEnabled) {
    statusText = format("已使能 · %@", t(MODE_NAMES[s.mode] ?? MODE_NAMES[0])); statusTone = "success"; statusSymbol = "circle.inset.filled";
  } else {
    statusText = t("已失能"); statusTone = "secondary"; statusSymbol = "circle.inset.filled";
  }

  const batteryText = s.commState === "connected" && s.batteryVoltage !== null ? `${s.batteryVoltage.toFixed(2)} V` : "— V";
  let batteryTone: Tone = "primary";
  if (s.batteryVoltage !== null) {
    if (s.robot.brownout || s.batteryVoltage < 7) batteryTone = "danger";
    else if (s.batteryVoltage < 11) batteryTone = "warning";
  }

  let explanation = "";
  if (s.estopLatched) explanation = t("急停已锁定；复位将请求重启机器人程序。");
  else if (remoteEstopReported) explanation = t("机器人仍报告急停；请在机器人页检查，或在驾驶页重启机器人程序。");
  else if (s.watchdogTripped) explanation = t("界面心跳异常，使能输出已冻结。");
  else if (!connected) explanation = t("先在「连接」页配置机器人。");
  else if (s.enabled) explanation = t("运行中。按 Return 失能，按空格急停。");

  // SafetyGate.canEnableNow: no re-enable while already enabled.
  const canEnable = !s.enabled && connected && !s.estopLatched && !robotEstop && !s.watchdogTripped;
  return { team: s.team, connected, robotEnabled, remoteEstopReported, statusText, statusTone, statusSymbol, batteryText, batteryTone, canEnable, explanation };
}
