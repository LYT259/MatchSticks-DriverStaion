// Reference fixtures for pixel-parity acceptance: the same model states as
// Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift, expressed as CoreStatus.
import type { CoreStatus } from "./core";
import { idleStatus } from "./hooks";

export type ReferenceState = "disconnected" | "connected" | "enabled" | "estop" | "practice";

export const REFERENCE_TEAM: Record<ReferenceState, number> = {
  disconnected: 0, connected: 1234, enabled: 1234, estop: 1234, practice: 1234,
};

export function referenceStatus(state: ReferenceState): CoreStatus {
  // DSModel defaults for a fresh connected model: zero loss / counters.
  const base: CoreStatus = { ...idleStatus, team: 1234, commState: "connected", host: "10.12.34.2", batteryVoltage: 12.42,
    lossPercent: 0, txCount: 0, rxCount: 0, canUtilizationPercent: 0, canBusOffCount: 0, canTxFullCount: 0,
    robot: { hasRobotCode: true, isRoboRIO: true, teleopMode: true, disabled: true } };
  switch (state) {
    case "disconnected": return idleStatus;
    case "connected": return base;
    case "enabled": return { ...base, batteryVoltage: 12.31, enabled: true, robot: { ...base.robot, enabled: true, disabled: false } };
    case "estop": return { ...base, batteryVoltage: 12.31, estopLatched: true, robot: { ...base.robot, estop: true } };
    case "practice": return { ...base, batteryVoltage: 12.2, enabled: true, robot: { ...base.robot, enabled: true, disabled: false },
      // The SwiftUI fixture sets phase/remaining on an idle sequencer, so its per-phase progress reads 0.
      practice: { active: true, phase: "teleoperated", phaseName: "遥控阶段", remaining: 63.4, progress: 0 } };
  }
}

export function isReferenceMode(): boolean {
  return new URLSearchParams(window.location.search).get("reference") === "1";
}

export function referenceLanguage(): "zh" | "en" {
  return new URLSearchParams(window.location.search).get("lang") === "en" ? "en" : "zh";
}

/** The shell passes the real system appearance (before it overrides the window theme for captures). */
export function referenceSystemDark(): boolean {
  return new URLSearchParams(window.location.search).get("system") === "dark";
}
