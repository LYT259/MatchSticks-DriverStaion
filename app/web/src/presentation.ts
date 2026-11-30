// Presentation helpers — mirrors `extension DSModel` in DSStyle.swift (uiStatus / uiStatusColor /
// enableExplanation / remoteEstopReported) and SafetyGate.canEnableNow, computed from the core status.
import type { CoreStatus } from "./core";

export type Tone = "primary" | "secondary" | "success" | "warning" | "danger";

export function remoteEstopReported(status: CoreStatus): boolean {
  return status.commState === "connected" && status.robot.estop === true;
}

export function canEnable(status: CoreStatus): boolean {
  return status.commState === "connected" && !status.watchdogTripped && !status.estopLatched && !remoteEstopReported(status) && !status.enabled;
}

export function uiStatus(status: CoreStatus): string {
  if (status.estopLatched || status.robot.estop) return "急停已锁定";
  if (status.watchdogTripped) return "控制已冻结";
  if (status.commState !== "connected") return "未连接机器人";
  if (status.robot.brownout) return "电池欠压";
  if (status.robot.codeStarting) return "机器人程序启动中";
  if (status.enabled && !status.robot.enabled) return "等待机器人使能";
  if (!status.enabled && status.robot.enabled) return "等待机器人失能";
  if (status.robot.enabled) return `已使能 · ${MODE_NAMES[status.mode] ?? "遥控"}`;
  return "已失能";
}

export function uiStatusTone(status: CoreStatus): Tone {
  if (status.estopLatched || status.robot.estop) return "danger";
  if (status.watchdogTripped) return "warning";
  if (status.commState !== "connected") return "secondary";
  if (status.robot.brownout) return "danger";
  if (status.enabled !== status.robot.enabled) return "warning";
  if (status.robot.enabled) return "success";
  return "secondary";
}

export function statusSymbol(status: CoreStatus): "exclamationmark.octagon.fill" | "exclamationmark.triangle.fill" | "circle.inset.filled" | "antenna.radiowaves.left.and.right.slash" {
  if (status.estopLatched || status.robot.estop) return "exclamationmark.octagon.fill";
  if (status.watchdogTripped || status.robot.brownout) return "exclamationmark.triangle.fill";
  return status.commState === "connected" ? "circle.inset.filled" : "antenna.radiowaves.left.and.right.slash";
}

export function enableExplanation(status: CoreStatus): string {
  if (status.estopLatched) return "急停已锁定；复位将请求重启机器人程序。";
  if (remoteEstopReported(status)) return "机器人仍报告急停；请在机器人页检查，或在驾驶页重启机器人程序。";
  if (status.watchdogTripped) return "界面心跳异常，使能输出已冻结。";
  if (status.commState !== "connected") return "先在「连接」页配置机器人。";
  if (status.enabled) return "运行中。按 Return 失能，按空格急停。";
  return "";
}

export function batteryTone(volts: number | null, brownout: boolean): "ok" | "low" | "critical" | "off" {
  if (volts === null) return "off";
  if (brownout || volts < 7) return "critical";
  if (volts < 11) return "low";
  return "ok";
}

export const MODE_NAMES = ["遥控", "自动", "测试"] as const;
export const ALLIANCE_NAMES = ["红 1", "红 2", "红 3", "蓝 1", "蓝 2", "蓝 3"] as const;

const TONE_COLOR: Record<Tone, string> = {
  primary: "var(--text-primary)", secondary: "var(--text-secondary)", success: "var(--success)", warning: "var(--warning)", danger: "var(--danger)",
};
export function toneColor(tone: Tone): string { return TONE_COLOR[tone]; }

export function formatClock(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  const rest = seconds - minutes * 60;
  return `${minutes}:${rest < 10 ? "0" : ""}${rest.toFixed(rest < 10 ? 1 : 1)}`;
}
