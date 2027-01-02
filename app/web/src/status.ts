// Derived UI state — reads backend CoreBridge safety-gate fields as the single source of truth (ADR-0021).
import { format, t } from "./i18n";
import type { CoreStatus, GlobalStopState } from "./core";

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
  canStartPractice: boolean;
  configLocked: boolean;
  roomControlsLocked: boolean;
  showShortcutHints: boolean;
  explanation: string;
  enableActionExplanation: string;
  practiceExplanation: string;
}

// Indexed by NIMode raw value: 0 teleoperated, 1 test, 2 autonomous.
const MODE_NAMES = ["遥控", "测试", "自动"];

/** Localized explanation for why global stop monitoring is not ready. Never includes shortcut hints. */
export function globalStopUnavailableMessage(state: GlobalStopState): string {
  switch (state) {
    case "secureInput":
      return t("macOS 安全输入正在阻止全局停机键。请退出密码输入或关闭终端的安全键盘输入，然后重新检测。");
    case "notSupported":
      return t("当前桌面环境不支持全局停机键监听（例如 Wayland），无法使能真实机器人。");
    case "listenerUnavailable":
      return t("全局停机键监听器未运行，无法使能机器人。请到「权限与帮助」查看状态，必要时退出并重新打开应用。");
    case "permissionRequired":
      return t("全局急停监听未就绪。请在「权限与帮助」开启输入监控并重新检测。");
    default:
      return t("全局急停监听尚未就绪，暂不能使能机器人。请到「权限与帮助」查看状态。");
  }
}

/** Localized actionable explanation for a backend CoreBridge.Refusal code. */
export function refusalExplanation(code: string | null | undefined, globalStopState: GlobalStopState): string {
  if (!code) return "";
  switch (code) {
    case "remoteEstop":
      return t("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。");
    case "estopLatched":
      return t("急停已锁定；复位将请求重启机器人程序。");
    case "notConnected":
      return t("先在「连接」页配置机器人。");
    case "watchdogUnhealthy":
      return t("界面心跳异常，使能输出已冻结。");
    case "globalStopUnavailable":
      return globalStopUnavailableMessage(globalStopState);
    case "practiceActive":
      return t("Practice 进行中");
    case "enabled":
      return t("机器人已使能，请先失能后再开始练习赛。");
    case "configChanging":
      return t("正在应用连接配置，请稍后再使能。");
    case "modeChanged":
      return t("切换模式时已先失能；请确认新模式后再重新使能。");
    case "roomReady":
      return t("已准备联机练习赛，控制权已交由联机时间表；取消准备后可手动控制。");
    case "roomMatchActive":
      return t("联机赛进行中（或武装倒数中），相关控制已锁定。");
    case "notInRoom":
      return t("当前不在任何房间内。");
    case "hostLost":
      return t("房主失联，暂时无法发送房间命令。");
    case "notInLobby":
      return t("当前房间不在大厅，无法执行此操作。");
    default:
      return format("拒绝使能：%@", code);
  }
}

/** Short label for an earlier `enableRefused` event after the blocking condition has already cleared. */
function refusalShortLabel(code: string): string {
  switch (code) {
    case "remoteEstop": return t("机器人报告急停");
    case "estopLatched": return t("急停已锁定");
    case "notConnected": return t("未连接机器人");
    case "watchdogUnhealthy": return t("界面心跳异常");
    case "globalStopUnavailable": return t("全局急停监听未就绪");
    case "practiceActive": return t("Practice 进行中");
    case "enabled": return t("机器人已使能");
    case "configChanging": return t("正在应用连接配置");
    case "modeChanged": return t("切换模式时已先失能");
    case "roomReady": return t("已准备联机练习赛");
    case "roomMatchActive": return t("联机赛进行中");
    case "notInRoom": return t("不在房间内");
    case "hostLost": return t("房主失联");
    case "notInLobby": return t("房间不在大厅");
    default: return code;
  }
}

export function derive(s: CoreStatus): Derived {
  const connected = s.commState === "connected";
  const robotEnabled = s.robot.enabled ?? false;
  const robotEstop = s.robot.estop ?? false;
  const remoteEstopReported = Boolean(s.remoteEstopReported);
  const watchdogUnhealthy = s.watchdogTripped || s.watchdogHealthy === false;

  let statusText = t("已失能");
  let statusTone: Tone = "secondary";
  let statusSymbol = "circle.inset.filled";
  if (s.estopLatched || remoteEstopReported || robotEstop) {
    statusText = t("急停已锁定"); statusTone = "danger"; statusSymbol = "exclamationmark.octagon.fill";
  } else if (watchdogUnhealthy) {
    statusText = t("控制已冻结"); statusTone = "warning"; statusSymbol = "exclamationmark.triangle.fill";
  } else if (!connected) {
    statusText = t("未连接机器人"); statusTone = "secondary"; statusSymbol = "antenna.radiowaves.left.and.right.slash";
  } else if (s.robot.brownout) {
    statusText = t("电池欠压"); statusTone = "danger"; statusSymbol = "exclamationmark.triangle.fill";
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

  const batteryText = connected && s.batteryVoltage !== null ? `${s.batteryVoltage.toFixed(2)} V` : "— V";
  let batteryTone: Tone = "secondary";
  if (connected && s.batteryVoltage !== null) {
    if (s.robot.brownout || s.batteryVoltage < 7) batteryTone = "danger";
    else if (s.batteryVoltage < 11) batteryTone = "warning";
    else batteryTone = "primary";
  }

  // Single source of truth: directly consume backend CoreBridge gate decisions (never recompute locally).
  const canEnable = Boolean(s.canEnable);
  const canStartPractice = Boolean(s.canStartPractice);
  const roomControlsLocked = Boolean(s.room?.controlsLocked);
  const configLocked = Boolean(s.configLocked) || roomControlsLocked;
  const showShortcutHints = Boolean(s.globalStopReady);

  let explanation = "";
  if (s.estopLatched) {
    explanation = refusalExplanation("estopLatched", s.globalStopState);
  } else if (s.enableRefusal) {
    explanation = refusalExplanation(s.enableRefusal, s.globalStopState);
  } else if (s.enabled) {
    explanation = showShortcutHints
      ? t("运行中。按 Return 失能，按空格急停。")
      : t("运行中。全局停机监听未就绪，请使用界面按钮失能或急停。");
  } else if (!canEnable) {
    explanation = s.enableRefused ? refusalExplanation(s.enableRefused, s.globalStopState) : t("当前不满足使能条件。");
  } else if (s.enableRefused === "modeChanged") {
    explanation = refusalExplanation("modeChanged", s.globalStopState);
  } else if (s.enableRefused) {
    explanation = format("上次使能被拒：%@", refusalShortLabel(s.enableRefused));
  }

  const enableActionExplanation = explanation || t("使能机器人（需已连接、无急停、停机键可用）。");
  const practiceExplanation = canStartPractice ? "" : refusalExplanation(s.practiceRefusal, s.globalStopState);

  return {
    team: s.team,
    connected,
    robotEnabled,
    remoteEstopReported,
    statusText,
    statusTone,
    statusSymbol,
    batteryText,
    batteryTone,
    canEnable,
    canStartPractice,
    configLocked,
    roomControlsLocked,
    showShortcutHints,
    explanation,
    enableActionExplanation,
    practiceExplanation,
  };
}
