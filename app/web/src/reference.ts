// Reference fixtures for pixel-parity acceptance: the same model states as
// Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift, expressed as CoreStatus.
import type { CoreStatus } from "./core";
import { idleStatus } from "./hooks";
import type { RoomStatus } from "./room";
import { presetGuardrails, type AIAuditPage, type AICLIHealthReport, type AIHostError, type AISnapshot } from "./ai";

import type { TopologyPreviewScenarioId } from "./roomTopology";

export type ReferenceState = "disconnected" | "connected" | "enabled" | "estop" | "practice";
export type ReferenceRoomState =
  | "entry"
  | "lobby"
  | "v2Lobby"
  | "armed"
  | "running"
  | "aborted"
  | "finished"
  | "hostLost"
  | "rejoining"
  | "previewSingle"
  | "previewUnassigned"
  | "previewPartial"
  | "previewFull"
  | "previewFaults"
  | "previewMember"
  | "previewEmergency";
export type ReferenceAIState =
  | "off"
  | "readOnly"
  | "idleDowngraded"
  | "listening"
  | "controlling"
  | "approval"
  | "physical"
  | "stale"
  | "error"
  | "stopping"
  | "cutoffError"
  | "auditExport"
  | "auditExportError"
  | "notConnectedError";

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
export function referenceRoomPreviewScenario(roomState: ReferenceRoomState | null): TopologyPreviewScenarioId | null {
  switch (roomState) {
    case "previewSingle": return "oneHostUnassigned";
    case "previewUnassigned": return "sixAllUnassigned";
    case "previewPartial": return "sixPartiallyAssigned";
    case "previewFull": return "sixFullyAssigned";
    case "previewFaults": return "linkDropAndRobotFaults";
    case "previewMember": return "memberPerspective";
    case "previewEmergency": return "v2EmergencyAndStale";
    default: return null;
  }
}

export function referenceRoomStatus(roomState: ReferenceRoomState | null, base: CoreStatus): CoreStatus {
  if (!roomState || roomState === "entry" || referenceRoomPreviewScenario(roomState) !== null) return base;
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
    case "v2Lobby":
      return {
        ...base,
        room: {
          ...baseRoom,
          local: { ...baseRoom.local!, isReady: false },
          ready: { consent: false, canReady: true },
          view: {
            schemaVersion: 2,
            protocol: "msrm-v2",
            roomID: "90071992547409931",
            roomCode: "004218",
            revision: "42",
            localMemberID: 1,
            source: "v2Authority",
            updatedAtMs: "1797240005000",
            stale: false,
            members: [
              {
                memberID: 1,
                isHost: true,
                device: {
                  deviceID: "11111111-2222-4333-8444-555555555551",
                  displayName: "Team 1234",
                  os: { family: "macOS", version: "26.2", distribution: null },
                },
                station: null,
                ready: false,
                presence: { state: "online", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
                roomLinks: [
                  { peerMemberID: 2, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
                  { peerMemberID: 2, kind: "wifi", state: "available", updatedAtMs: "1797240005000", stale: false },
                  { peerMemberID: 3, kind: "wifi", state: "connecting", updatedAtMs: "1797240005000", stale: false },
                ],
                robot: { connection: "connected", linkKind: "ethernet", evidence: "localDirect", updatedAtMs: "1797240005000", stale: false },
                emergency: { state: "notLatched", originMemberID: null, incidentSequence: null, evidence: "localDirect", updatedAtMs: "1797240005000", stale: false, lastKnownState: "notLatched" },
              },
              {
                memberID: 2,
                isHost: false,
                device: {
                  deviceID: "11111111-2222-4333-8444-555555555552",
                  displayName: "Team 254",
                  os: { family: "windows", version: "10.0.22631", distribution: null },
                },
                station: 3,
                ready: true,
                presence: { state: "online", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
                roomLinks: [
                  { peerMemberID: 1, kind: "ethernet", state: "available", updatedAtMs: "1797240005000", stale: false },
                  { peerMemberID: 1, kind: "wifi", state: "available", updatedAtMs: "1797240005000", stale: false },
                ],
                robot: { connection: "connected", linkKind: "wifi", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false },
                emergency: { state: "latched", originMemberID: 2, incidentSequence: "90071992547409955", evidence: "hostReport", updatedAtMs: "1797240005000", stale: false, lastKnownState: "latched" },
              },
              {
                memberID: 3,
                isHost: false,
                device: {
                  deviceID: "11111111-2222-4333-8444-555555555553",
                  displayName: "Team 1678",
                  os: { family: "linux", version: "24.04", distribution: "ubuntu" },
                },
                station: 1,
                ready: false,
                presence: { state: "offline", evidence: "hostReport", updatedAtMs: "1797240001000", stale: true },
                roomLinks: [
                  { peerMemberID: 1, kind: "wifi", state: "down", updatedAtMs: "1797240001000", stale: true },
                ],
                robot: { connection: "unknown", linkKind: "unknown", evidence: "staleReport", updatedAtMs: "1797240001000", stale: true },
                emergency: { state: "unknown", originMemberID: null, incidentSequence: null, evidence: "staleReport", updatedAtMs: "1797240001000", stale: true, lastKnownState: "latched" },
              },
            ],
          },
        },
      };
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
    default:
      return base;
  }
}

export function referenceRoomState(): ReferenceRoomState | null {
  if (typeof window === "undefined") return null;
  const raw = new URLSearchParams(window.location.search).get("roomState");
  if (
    raw === "entry" ||
    raw === "lobby" ||
    raw === "v2Lobby" ||
    raw === "armed" ||
    raw === "running" ||
    raw === "aborted" ||
    raw === "finished" ||
    raw === "hostLost" ||
    raw === "rejoining" ||
    raw === "previewSingle" ||
    raw === "previewUnassigned" ||
    raw === "previewPartial" ||
    raw === "previewFull" ||
    raw === "previewFaults" ||
    raw === "previewMember" ||
    raw === "previewEmergency"
  ) {
    return raw;
  }
  return null;
}

export function referenceAIState(): ReferenceAIState | null {
  if (typeof window === "undefined") return null;
  const raw = new URLSearchParams(window.location.search).get("aiState");
  if (
    raw === "off" ||
    raw === "readOnly" ||
    raw === "idleDowngraded" ||
    raw === "listening" ||
    raw === "controlling" ||
    raw === "approval" ||
    raw === "physical" ||
    raw === "stale" ||
    raw === "error" ||
    raw === "stopping" ||
    raw === "cutoffError" ||
    raw === "auditExport" ||
    raw === "auditExportError" ||
    raw === "notConnectedError"
  ) {
    return raw;
  }
  return null;
}

/** Visual-verification fixtures for AIControlPage (used strictly under `?reference=1`). */
export function referenceAIFixture(aiState: ReferenceAIState): {
  hostFixture: {
    snapshot: AISnapshot | null;
    stale?: boolean;
    loadError?: AIHostError | null;
    actionError?: AIHostError | null;
    stopping?: boolean;
  };
  pageFixtures: {
    auditPage?: AIAuditPage | null;
    auditLimit?: number;
    auditError?: AIHostError | null;
    exportState?: { jsonl: string; lines: number; bytes: number; delivery: "picker" | "download" | "preview"; showPreview?: boolean; copied?: boolean } | null;
    exportError?: AIHostError | null;
    cliHealth?: AICLIHealthReport | null;
    cliError?: AIHostError | null;
  };
} {
  const baseAudit: AIAuditPage = {
    nextBefore: 40,
    records: [
      { seq: 44, time: 1797240002.125, session: "s-1", action: "input.set", params: { slot: 0, axes: [0.85, 0] }, decision: "allowed" },
      { seq: 43, time: 1797240001.41, session: "s-1", action: "enable", params: { mode: "teleop", duration: 5 }, decision: "denied", errorCode: "NOT_CONNECTED", reason: "robot_connection_lost" },
      { seq: 42, time: 1797240000.85, session: "s-1", action: "nt.set", params: { topic: "/Tuning/kP", type: "double", value: 0.42 }, decision: "failed", errorCode: "TIMEOUT", reason: "timeout" },
      { seq: 41, time: 1797240000.05, session: "-", action: "desktop.listen", params: { level: "askBeforeAct" }, decision: "event" },
    ],
  };
  const legacyExportAudit: AIAuditPage = {
    nextBefore: 46,
    records: [
      { seq: 101, time: 1797243100, session: "s-1", action: "live-0", params: { mode: "teleop" }, decision: "allowed" },
      { seq: 100, time: 1797243099, session: "s-1", action: "backup-99", params: null, decision: "event" },
      { seq: 90, time: 1797243190, session: "s-1", action: "live-90", params: { duration: 5 }, decision: "denied", errorCode: "DENIED_BY_POLICY", reason: "simulation_only" },
      { seq: 90, time: 1797243089, session: "s-1", action: "backup-89", params: null, decision: "event" },
      { seq: 46, time: 1797243146, session: "s-1", action: "live-46", params: null, decision: "failed", errorCode: "TIMEOUT", reason: "timeout" },
      { seq: 46, time: 1797243045, session: "s-1", action: "backup-45", params: null, decision: "event" },
    ],
  };
  const baseCLI: AICLIHealthReport = {
    installed: true,
    binaryAvailable: true,
    onPath: true,
    shadowed: false,
    healthy: true,
    pathIssue: null,
    listening: aiState !== "off",
    tokenReady: aiState !== "off",
    authenticatedSessions: aiState === "off" || aiState === "readOnly" || aiState === "idleDowngraded" || aiState === "listening" ? 0 : 1,
  };
  if (aiState === "error") {
    return {
      hostFixture: { snapshot: null, loadError: { code: "UNAVAILABLE", reason: "desktop_unavailable" } },
      pageFixtures: {
        auditError: { code: "UNAVAILABLE", reason: "desktop_unavailable" },
        cliError: { code: "DENIED_BY_POLICY", reason: "unsafe_cli_path" },
      },
    };
  }
  const approvalLike = aiState === "approval" || aiState === "stopping" || aiState === "cutoffError" || aiState === "notConnectedError";
  const configuredLevel = aiState === "off"
    ? "off"
    : aiState === "readOnly"
      ? "readOnly"
      : approvalLike
        ? "askBeforeAct"
        : "simOnly";
  const idleDowngraded = aiState === "idleDowngraded";
  const effectiveLevel = idleDowngraded ? "readOnly" : configuredLevel;
  const guardrails = presetGuardrails(configuredLevel);
  if (aiState === "controlling" || approvalLike || aiState === "physical") {
    guardrails.maxStickMagnitude = 0.5;
    guardrails.allowVirtualInput = true;
    guardrails.allowNT4Write = true;
    guardrails.nt4WritePrefixAllowlist = ["/Tuning/", "/SmartDashboard/"];
  }
  const activeLease = aiState === "controlling"
    ? { id: 7, mode: "teleop" as const, target: "127.0.0.1", startedAt: 100, renewalDeadline: 101, hardStopAt: 105, requestedDuration: 5 }
    : undefined;
  const idleRevokeArmed = !activeLease && !idleDowngraded && (configuredLevel === "simOnly" || configuredLevel === "askBeforeAct");
  const virtualInput = aiState === "controlling"
    ? { neutral: false, activeSlots: [{ slot: 0, axes: [0.5, -0.2], buttons: "3", povs: [90] }] }
    : { neutral: true, activeSlots: [] };
  const snapshot: AISnapshot = {
    policy: {
      level: configuredLevel,
      levelSummary: "",
      guardrails,
      allows: {
        attach: configuredLevel !== "off",
        read: configuredLevel !== "off",
        control: effectiveLevel === "simOnly" || effectiveLevel === "askBeforeAct",
        realRobot: false,
      },
    },
    lease: {
      configuredLevel,
      effectiveLevel,
      idleDowngraded,
      breakerRejectionsInWindow: 0,
      activeLease,
      leaseSecondsRemaining: aiState === "controlling" ? 0.7 : undefined,
      hardStopSecondsRemaining: aiState === "controlling" ? 3.8 : undefined,
      idleSecondsRemaining: idleRevokeArmed ? 542 : undefined,
    },
    paused: false,
    sessions: aiState === "off" || aiState === "readOnly" || aiState === "idleDowngraded" || aiState === "listening"
      ? []
      : [{ id: "s-1", client: { untrusted: true, source: "log.metadata", truncated: false, originalByteCount: 15, text: "codex-tuning-v1" } }],
    listening: aiState !== "off",
    owner: aiState === "controlling" ? "s-1" : null,
    lastCommand: aiState === "controlling" ? "input.set" : approvalLike ? "enable" : null,
    lastStop: aiState === "physical" ? "human_intervention" : null,
    pending: approvalLike
      ? [{
          id: "req-demo-1",
          request: { session: "s-1", method: "enable", target: "127.0.0.1", params: { mode: "teleop", duration: 5 }, leaseId: null },
          rawParamsJson: '{"duration":5,"mode":"teleop"}',
          rawRequestJson: '{"leaseId":null,"method":"enable","params":{"duration":5,"mode":"teleop"},"session":"s-1","target":"127.0.0.1"}',
          secondsRemaining: 22.4,
          untrusted: true,
        }]
      : [],
    target: aiState === "off" || aiState === "notConnectedError" ? null : "127.0.0.1",
    safety: {
      enabled: aiState === "controlling",
      connected: aiState !== "off" && aiState !== "notConnectedError",
      mode: 0,
      lease: activeLease ?? null,
      lastEnd: null,
      virtualInput,
      globalStopReady: true,
      estop: false,
      remoteEstop: false,
      watchdogHealthy: true,
      monitored: true,
      loopback: aiState !== "off" && aiState !== "notConnectedError",
      paused: false,
    },
    virtualInput,
    inputHistory: aiState === "controlling" || aiState === "physical"
      ? [{
          id: 12,
          slot: 0,
          session: "s-1",
          requested: { axes: [0.85, -0.2], buttons: "3", povs: [90] },
          applied: { axes: [0.5, -0.2], buttons: "3", povs: [90] },
          sent: { axes: [0.496, -0.203], buttons: "3", povs: [90] },
        }]
      : [],
    ntWrites: aiState === "controlling" || approvalLike
      ? [{
          topic: { untrusted: true, source: "nt4.topic", truncated: false, originalByteCount: 10, text: "/Tuning/kP" },
          session: "s-1",
          untrusted: true,
          before: { type: "double", value: 0.3 },
          after: { type: "double", value: 0.42 },
        }]
      : [],
    arbitration: aiState === "physical" ? "physical" : aiState === "controlling" ? "virtual" : "neutral",
  };
  return {
    hostFixture: {
      snapshot,
      stale: aiState === "stale",
      stopping: aiState === "stopping",
      actionError: aiState === "cutoffError"
        ? { code: "IPC_ERROR", reason: "invoke_rejected", action: "cutoff" }
        : aiState === "notConnectedError"
          ? { code: "NOT_CONNECTED", reason: "robot_connection_lost" }
          : null,
    },
    pageFixtures: {
      auditPage: aiState === "auditExport" || aiState === "auditExportError" ? legacyExportAudit : baseAudit,
      auditLimit: aiState === "auditExport" || aiState === "auditExportError" ? 100 : undefined,
      exportState: aiState === "auditExport"
        ? {
            jsonl: `${legacyExportAudit.records.map((r) => JSON.stringify(r)).join("\n")}\n`,
            lines: 101,
            bytes: 11249,
            delivery: "download",
            showPreview: false,
            copied: false,
          }
        : null,
      exportError: aiState === "auditExportError"
        ? { code: "CONFLICT", reason: "audit_export_page_mismatch" }
        : null,
      cliHealth: baseCLI,
    },
  };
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
