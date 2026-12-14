// Thin wrapper over the Tauri commands exposed by the Rust shell (src-tauri/src/core.rs).
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import type { RoomStatus } from "./room";

export type CommState = "idle" | "searching" | "connected";

export type GlobalStopState =
  | "ready"
  | "permissionRequired"
  | "listenerUnavailable"
  | "secureInput"
  | "notSupported"
  | "notReported";

export type LifecycleMonitorState = "active" | "unavailable" | "unknown";

export type RefusalCode =
  | "remoteEstop"
  | "estopLatched"
  | "notConnected"
  | "watchdogUnhealthy"
  | "globalStopUnavailable"
  | "practiceActive"
  | "enabled"
  | "configChanging"
  | "modeChanged"
  | "roomReady"
  | "roomMatchActive"
  | "notInRoom"
  | "hostLost"
  | "notInLobby";

export interface RobotFlags {
  estop?: boolean;
  brownout?: boolean;
  codeStarting?: boolean;
  enabled?: boolean;
  hasRobotCode?: boolean;
  isRoboRIO?: boolean;
  testMode?: boolean;
  autonomousMode?: boolean;
  teleopMode?: boolean;
  disabled?: boolean;
}

export interface CoreStatus {
  /** Team number passed to the last configure (0 = none); the sidebar shows it as "TEAM n". */
  team: number;
  commState: CommState;
  host: string | null;
  enabled: boolean;
  estopLatched: boolean;
  mode: number;
  alliance: number;
  enableRefused: string | null;
  watchdogTripped: boolean;
  autoDisabledReason: string | null;
  lossPercent: number | null;
  rttMillis: number | null;
  txCount: number | null;
  rxCount: number | null;
  batteryVoltage: number | null;
  // 0x06 是 Block 和空闲字节数。桥接未收到该标签时会省略这两个字段。
  ramBlock?: number | null;
  ramFreeBytes?: number | null;
  diskFreeBytes: number | null;
  watchdogFed: boolean | null;
  // 机器人 0x05 遥测：每项为一颗机器人核心的四档负载（0–100 刻度），不是本机 CPU 数据。
  cpuCores: number[][];
  // 机器人 0x0E 遥测：总线利用率原始比例（0–1 刻度），展示时换算为 0–100%。
  canUtilizationPercent: number | null;
  canBusOffCount: number | null;
  canTxFullCount: number | null;
  robot: RobotFlags;
  opModes: Record<string, string>[];
  joystickCount: number;
  practice: { active: boolean; phase: string; phaseName: string; remaining: number; progress: number };
  events: { seq: number; kind: string; value: string }[];
  logs: string[];
  logSeq: number;
  // ADR-0021 backend safety-parity fields (single source of truth from CoreBridge).
  remoteEstopReported: boolean;
  watchdogHealthy: boolean;
  globalStopReady: boolean;
  globalStopState: GlobalStopState;
  stopGateExempt: boolean;
  probeSession: boolean;
  canEnable: boolean;
  enableRefusal: string | null;
  canStartPractice: boolean;
  practiceRefusal: string | null;
  configLocked: boolean;
  lifecycleMonitor: LifecycleMonitorState;
  heartbeatAgeMillis: number | null;
  // ADR-0024 multiplayer practice room state (always emitted by CoreBridge; optional here for legacy fixtures).
  room?: RoomStatus;
}

export interface PracticeConfig {
  autoTime: number; teleopTime: number; delayTime: number;
  startDelay?: number; transitionShift?: number; allianceShift?: number; endgame?: number; warningTime?: number;
}

export interface PracticePreset {
  year: number; autoTime: number; teleopTime: number; teleopDelay: number; endgameWarningTime: number | null;
}

export const core = {
  configure: (team: number, manualIp: string | null, protocolKind: number) =>
    invoke<number>("core_configure", { team, manualIp, protocolKind }),
  start: () => invoke<number>("core_start"),
  stop: () => invoke<number>("core_stop"),
  refresh: () => invoke<number>("core_refresh"),
  setControl: (enabled: boolean, estop: boolean, mode: number, alliance: number) =>
    invoke<number>("core_set_control", { enabled, estop, mode, alliance }),
  triggerDisable: () => invoke<number>("core_trigger_disable"),
  clearEstop: () => invoke<number>("core_clear_estop"),
  requestListenAccess: () => invoke<number>("core_request_listen_access"),
  /** Starts the practice sequencer; `config` matches CoreBridge.PracticeConfig (seconds). */
  practiceStart: (config: PracticeConfig) => invoke<number>("core_practice_start", { json: JSON.stringify(config) }),
  practiceStop: () => invoke<number>("core_practice_stop"),
  practicePresets: () => invoke<PracticePreset[]>("core_practice_presets"),
  request: (rebootRoboRIO: boolean, restartCode: boolean) =>
    // Tauri 2 命令宏按 camelCase 将 Rust 参数 reboot_roborio 映射为 rebootRoborio
    invoke<number>("core_request", { rebootRoborio: rebootRoboRIO, restartCode }),
  onStatus: (handler: (status: CoreStatus) => void) =>
    listen<CoreStatus>("core://status", (event) => handler(event.payload)),
};
