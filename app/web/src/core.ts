// Thin wrapper over the Tauri commands exposed by the Rust shell (src-tauri/src/core.rs).
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";

export type CommState = "idle" | "searching" | "connected";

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
  ramUsedBytes: number | null;
  ramTotalBytes: number | null;
  diskFreeBytes: number | null;
  watchdogFed: boolean | null;
  cpuCores: number[][];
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
  clearEstop: () => invoke<number>("core_clear_estop"),
  /** Starts the practice sequencer; `config` matches CoreBridge.PracticeConfig (seconds). */
  practiceStart: (config: PracticeConfig) => invoke<number>("core_practice_start", { json: JSON.stringify(config) }),
  practiceStop: () => invoke<number>("core_practice_stop"),
  practicePresets: () => invoke<PracticePreset[]>("core_practice_presets"),
  request: (rebootRoboRIO: boolean, restartCode: boolean) =>
    invoke<number>("core_request", { rebootRoboRIO, restartCode }),
  onStatus: (handler: (status: CoreStatus) => void) =>
    listen<CoreStatus>("core://status", (event) => handler(event.payload)),
};
