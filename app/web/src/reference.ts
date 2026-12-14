// Reference fixtures for pixel-parity acceptance: the same model states as
// Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift, expressed as CoreStatus.
import type { CoreStatus } from "./core";
import { idleStatus } from "./hooks";
import type { RoomStatus } from "./room";

export type ReferenceState = "disconnected" | "connected" | "enabled" | "estop" | "practice";
export type ReferenceRoomState = "entry" | "lobby" | "armed" | "running" | "aborted" | "finished" | "hostLost" | "rejoining";

export const REFERENCE_TEAM: Record<ReferenceState, number> = {
  disconnected: 0, connected: 1234, enabled: 1234, estop: 1234, practice: 1234,
};

export function referenceStatus(state: ReferenceState): CoreStatus {
  // DSModel defaults for a fresh connected model: zero loss / counters, ready stop listener & active lifecycle monitor.
  const readyIdle: CoreStatus = {
    ...idleStatus,
    globalStopReady: true,
    globalStopState: "ready",
    lifecycleMonitor: "active",
  };
  const base: CoreStatus = {
    ...readyIdle,
    team: 1234, commState: "connected", host: "10.12.34.2", batteryVoltage: 12.42,
    lossPercent: 0, txCount: 0, rxCount: 0, canUtilizationPercent: null, canBusOffCount: null, canTxFullCount: null,
    robot: { hasRobotCode: true, isRoboRIO: true, teleopMode: true, disabled: true },
    canEnable: true, enableRefusal: null, canStartPractice: true, practiceRefusal: null, configLocked: false,
  };
  switch (state) {
    case "disconnected": return readyIdle;
    case "connected": return base;
    case "enabled": return {
      ...base, batteryVoltage: 12.31, enabled: true, canEnable: false, enableRefusal: null,
      canStartPractice: false, practiceRefusal: "enabled", configLocked: true,
      robot: { ...base.robot, enabled: true, disabled: false },
    };
    case "estop": return {
      ...base, batteryVoltage: 12.31, estopLatched: true, remoteEstopReported: true,
      canEnable: false, enableRefusal: "remoteEstop", canStartPractice: false, practiceRefusal: "remoteEstop",
      robot: { ...base.robot, estop: true },
    };
    case "practice": return {
      ...base, batteryVoltage: 12.2, enabled: true, canEnable: false, enableRefusal: null,
      canStartPractice: false, practiceRefusal: "practiceActive", configLocked: true,
      robot: { ...base.robot, enabled: true, disabled: false },
      // The SwiftUI fixture sets phase/remaining on an idle sequencer, so its per-phase progress reads 0.
      practice: { active: true, phase: "teleoperated", phaseName: "遥控阶段", remaining: 63.4, progress: 0 },
    };
  }
}

/** Optional `?roomState=` fixture used solely by `?reference=1` visual verification captures of PracticeRoomPage. */
export function referenceRoomStatus(roomState: ReferenceRoomState | null, base: CoreStatus): CoreStatus {
  if (!roomState || roomState === "entry") return base;
  const members = [
    { id: 1, name: "Team 1234", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"] as ("auto" | "transition" | "teleop")[], isConnected: true },
    { id: 2, name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"] as ("auto" | "transition" | "teleop")[], isConnected: true },
    { id: 3, name: "Team 1678", station: 1, isHost: false, isReady: false, editGrants: [] as ("auto" | "transition" | "teleop")[], isConnected: false },
  ];
  const participants = [
    { id: 1, name: "Team 1234", station: 0 },
    { id: 2, name: "Team 254", station: 3 },
  ];
  const schedule = { autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135 };
  const baseRoom: RoomStatus = {
    role: "host",
    stage: "hosting",
    roomCode: "004218",
    port: 19795,
    link: "connected",
    binding: { kind: "interface", name: "en0", address: "192.168.1.24" },
    local: { name: "Team 1234", station: 0, isHost: true, isReady: true, editGrants: ["auto", "transition", "teleop"], isConnected: true },
    snapshot: { roomCode: "004218", schedule, state: { kind: "lobby" }, members },
    run: { state: "idle" },
    ready: { consent: true, canReady: true },
    start: { canStart: true, canAbort: false, canReturnToLobby: false },
    edit: { auto: true, transition: true, teleop: true },
    controlsLocked: false,
    events: [
      { seq: 1, kind: "stage", value: "hosting" },
      { seq: 2, kind: "joined", value: "2" },
    ],
  };
  switch (roomState) {
    case "lobby":
      return { ...base, canEnable: false, enableRefusal: "roomReady", canStartPractice: false, practiceRefusal: "roomReady", room: baseRoom };
    case "armed":
      return {
        ...base,
        canEnable: false, enableRefusal: "roomMatchActive", canStartPractice: false, practiceRefusal: "roomMatchActive", configLocked: true,
        room: {
          ...baseRoom,
          snapshot: { ...baseRoom.snapshot!, state: { kind: "armed", matchID: 1, participants } },
          run: { state: "armed", matchID: 1, phase: "auto", startIn: 3.4 },
          start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
          controlsLocked: true,
        },
      };
    case "running":
      return {
        ...base,
        enabled: true, canEnable: false, enableRefusal: null, canStartPractice: false, practiceRefusal: "roomMatchActive", configLocked: true,
        robot: { ...base.robot, enabled: true, disabled: false },
        room: {
          ...baseRoom,
          snapshot: { ...baseRoom.snapshot!, state: { kind: "running", matchID: 1, participants } },
          run: { state: "running", matchID: 1, phase: "teleop", phaseRemaining: 98.5, remaining: 98.5 },
          start: { canStart: false, refusal: "notInLobby", canAbort: true, canReturnToLobby: false },
          controlsLocked: true,
        },
      };
    case "aborted":
      return {
        ...base,
        canEnable: false, enableRefusal: "roomMatchActive", canStartPractice: false, practiceRefusal: "roomMatchActive", configLocked: true,
        room: {
          ...baseRoom,
          role: "member", stage: "inRoom", memberID: 2,
          local: { name: "Team 254", station: 3, isHost: false, isReady: false, editGrants: ["teleop"], isConnected: true },
          snapshot: { ...baseRoom.snapshot!, state: { kind: "running", matchID: 1, participants } },
          run: { state: "aborted", matchID: 1, reason: "teleopRefused", refusal: "globalStopUnavailable" },
          ready: { consent: false, canReady: false, refusal: "roomMatchActive" },
          start: undefined,
          edit: { auto: false, transition: false, teleop: false },
          controlsLocked: true,
          events: [{ seq: 3, kind: "localAbort", value: "teleopRefused" }, { seq: 4, kind: "readyWithdrawn", value: "rejected" }],
        },
      };
    case "finished":
      return {
        ...base,
        room: {
          ...baseRoom,
          local: { ...baseRoom.local!, isReady: false },
          snapshot: {
            ...baseRoom.snapshot!,
            state: { kind: "finished", matchID: 1, endReason: "completed", participants },
            members: members.map((m) => ({ ...m, isReady: false })),
          },
          run: { state: "finished", matchID: 1 },
          ready: { consent: false, canReady: false, refusal: "notInLobby" },
          start: { canStart: false, refusal: "notInLobby", canAbort: false, canReturnToLobby: true },
          controlsLocked: false,
        },
      };
    case "hostLost":
      return {
        ...base,
        room: {
          ...baseRoom,
          role: "member", stage: "hostLost", link: "waiting", memberID: 2,
          // Matches MatchRoomClient.enterHostLost: stale snapshot keeps pre-disconnect local.isReady=true
          // while ready.consent=false and ready.canReady=false (refusal=hostLost).
          local: { name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
          ready: { consent: false, canReady: false, refusal: "hostLost" },
          start: undefined,
          edit: { auto: false, transition: false, teleop: false },
          controlsLocked: false,
        },
      };
    case "rejoining":
      return {
        ...base,
        room: {
          ...baseRoom,
          role: "member", stage: "rejoining", link: "connecting", memberID: 2,
          // Matches MatchRoomClient.beginRejoin: stale lobby snapshot retained while reattaching.
          local: { name: "Team 254", station: 3, isHost: false, isReady: true, editGrants: ["teleop"], isConnected: true },
          ready: { consent: false, canReady: false, refusal: "hostLost" },
          start: undefined,
          edit: { auto: false, transition: false, teleop: false },
          controlsLocked: false,
        },
      };
  }
}

export function referenceRoomState(): ReferenceRoomState | null {
  if (typeof window === "undefined") return null;
  const raw = new URLSearchParams(window.location.search).get("roomState");
  if (
    raw === "entry" ||
    raw === "lobby" ||
    raw === "armed" ||
    raw === "running" ||
    raw === "aborted" ||
    raw === "finished" ||
    raw === "hostLost" ||
    raw === "rejoining"
  ) {
    return raw;
  }
  return null;
}

export function isReferenceMode(): boolean {
  return typeof window !== "undefined" && new URLSearchParams(window.location.search).get("reference") === "1";
}

export function referenceLanguage(): "zh" | "en" {
  return typeof window !== "undefined" && new URLSearchParams(window.location.search).get("lang") === "en" ? "en" : "zh";
}

/** The shell passes the real system appearance (before it overrides the window theme for captures). */
export function referenceSystemDark(): boolean {
  return typeof window !== "undefined" && new URLSearchParams(window.location.search).get("system") === "dark";
}
