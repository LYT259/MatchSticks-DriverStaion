// Protocol-agnostic presentation model, deterministic layout engine, live adapter,
// and isolated simulation preview fixtures for the Multiplayer Practice Room topology view.
//
// Real-data boundary (ADR-0024 / Red Book §2.5):
// - `buildLiveRoomTopology` reads strictly from live `RoomStatus` and local `CoreStatus`.
//   It NEVER fabricates remote OS types, remote robot connections, or multi-link / Bluetooth state.
// - Simulation scenarios in this module are strictly isolated for explicit preview mode and tests.

import type { CoreStatus } from "./core";
import {
  parseRoomStateView,
  type RoomEvidenceSource,
  type RoomMember,
  type RoomPresenceState,
  type RoomProtocolVersion,
  type RoomStateView,
  type RoomStatus,
  type RoomViewEmergencyState,
  type RoomViewOS,
} from "./room";

export type ComputerPlatform =
  | "macOS"
  | "windows10"
  | "windows11"
  | "windowsOther"
  | "ubuntu"
  | "linuxOther"
  | "unknown";

export type EmergencyDisplayKind =
  | "localLatched"
  | "remoteLatched"
  | "staleExpired"
  | "unknown"
  | "notLatched";

export type RobotConnectionState =
  | "disconnected"
  | "connecting"
  | "connected"
  | "interrupted"
  | "unknown";

export type RobotLinkMedium = "ethernet" | "wifi" | "none" | "unknown";

export type PeerTransportKind = "ethernet" | "wifi" | "bluetooth" | "lan";

export type PeerTransportStatus = "connected" | "degraded" | "interrupted";

export interface PeerTransport {
  kind: PeerTransportKind;
  status: PeerTransportStatus;
  /** True when the underlying v2 link reported `protocolConflict`. */
  conflict?: boolean;
}

export interface TopologyPeerLink {
  id: string;
  fromId: number;
  toId: number;
  transports: PeerTransport[];
  stale?: boolean;
}

export interface TopologyComputerNode {
  id: number;
  deviceID: string | null;
  name: string;
  isHost: boolean;
  isLocal: boolean;
  isSimulated: boolean;
  platform: ComputerPlatform;
  osFamily: string;
  osVersion: string | null;
  osDistribution: string | null;
  /** `null` = unassigned (sits on the dashed unassigned circle). `0..5` = Red 1..3 / Blue 1..3. */
  station: number | null;
  isReady: boolean;
  roomConnected: boolean;
  presenceState: RoomPresenceState;
  presenceEvidence: RoomEvidenceSource;
  presenceStale: boolean;
  /** True when any remote evidence (presence, robot, or E-Stop) is stale/expired (e.g. disconnected member or aged report). Never true for local direct facts. */
  remoteEvidenceStale: boolean;
  robotState: RobotConnectionState;
  robotMedium: RobotLinkMedium;
  robotEvidence: RoomEvidenceSource;
  robotStale: boolean;
  /** Optional short robot tag (e.g. "1234" or "Robot"). */
  robotLabel?: string;
  emergencyState: RoomViewEmergencyState;
  emergencyEvidence: RoomEvidenceSource;
  emergencyStale: boolean;
  emergencyOriginMemberId: number | null;
  emergencyIncidentSequence: string | null;
  emergencyLastKnownState: "latched" | "notLatched" | null;
  updatedAtMs: string | null;
}

export interface RoomTopologyModel {
  isSimulatedPreview: boolean;
  protocolVersion: RoomProtocolVersion;
  roomID: string | null;
  roomCode: string;
  revision: string;
  dataSource: "v1Bridge" | "v2Authority" | "simulatedPreview" | "unavailable";
  updatedAtMs: string | null;
  isStale: boolean;
  stageKind: "lobby" | "armed" | "running" | "finished" | "hostLost" | "rejoining";
  localMemberId: number | null;
  viewerIsHost: boolean;
  canAssignStations: boolean;
  canUnassignStations: boolean;
  canKickMembers: boolean;
  members: TopologyComputerNode[];
  peerLinks: TopologyPeerLink[];
}

/**
 * Classifies OS strictly from structured `RoomViewOS` (ADR-0031):
 * - NEVER guesses OS from device names or navigator userAgent.
 * - Windows 11 requires build >= 22000; Windows 10 requires 10240..21999; otherwise "windowsOther".
 * - Ubuntu requires explicit `distribution === "ubuntu"`; otherwise "linuxOther".
 */
export function classifyPlatformFromOS(os: RoomViewOS | null | undefined): ComputerPlatform {
  if (!os || typeof os.family !== "string") return "unknown";
  const family = os.family.trim().toLowerCase();
  if (family === "macos" || family === "darwin") return "macOS";
  if (family === "windows") {
    const build = parseWindowsBuildNumber(os.version);
    if (build !== null) {
      if (build >= 22000) return "windows11";
      if (build >= 10240) return "windows10";
    }
    return "windowsOther";
  }
  if (family === "linux") {
    if (typeof os.distribution === "string" && os.distribution.trim().toLowerCase() === "ubuntu") {
      return "ubuntu";
    }
    return "linuxOther";
  }
  return "unknown";
}

function parseWindowsBuildNumber(version: string | null | undefined): number | null {
  if (typeof version !== "string" || version.trim().length === 0) return null;
  const parts = version.trim().split(".");
  if (parts.length < 3) return null;
  const major = Number(parts[0]);
  const build = Number(parts[2]);
  if (!Number.isInteger(major) || !Number.isInteger(build) || major < 10 || build <= 0) return null;
  return build;
}

/** Classifies a member's E-Stop state into the 4 ADR-0031 safety categories (plus non-latched). */
export function classifyEmergencyDisplay(member: Pick<
  TopologyComputerNode,
  "emergencyState" | "emergencyEvidence" | "emergencyStale"
>): EmergencyDisplayKind {
  if (member.emergencyState === "latched" && member.emergencyEvidence === "localDirect") {
    return "localLatched";
  }
  if (member.emergencyStale || member.emergencyEvidence === "staleReport") {
    return "staleExpired";
  }
  if (
    member.emergencyState === "latched" &&
    (member.emergencyEvidence === "hostReport" || member.emergencyEvidence === "freshHeartbeat")
  ) {
    return "remoteLatched";
  }
  if (member.emergencyState === "notLatched") {
    return "notLatched";
  }
  return "unknown";
}

/** True when a remote member has stale/expired presence, robot, or E-Stop evidence. Local direct facts are never stale. */
export function isMemberRemoteEvidenceStale(
  member: Pick<TopologyComputerNode, "isLocal" | "presenceStale" | "robotStale" | "emergencyStale">,
): boolean {
  return !member.isLocal && (member.presenceStale || member.robotStale || member.emergencyStale);
}

export interface RoomEmergencyOriginInfo {
  memberId: number;
  displayName: string | null;
}

export interface RoomTopologySafetySummary {
  localLatched: TopologyComputerNode[];
  remoteLatched: TopologyComputerNode[];
  staleExpired: TopologyComputerNode[];
  staleLastKnownLatched: TopologyComputerNode[];
  staleRemoteEvidence: TopologyComputerNode[];
  unknownPeers: TopologyComputerNode[];
  activeOrigins: RoomEmergencyOriginInfo[];
  incidentSequences: string[];
  hasRoomWideEstop: boolean;
  shouldShowStrip: boolean;
}

/** Summarizes room-wide E-Stop latches, trigger origin(s), incident sequences, and stale remote evidence without ever claiming unconfirmed "All Stopped". */
export function summarizeRoomTopologySafety(model: Pick<RoomTopologyModel, "members" | "isStale">): RoomTopologySafetySummary {
  const localLatched: TopologyComputerNode[] = [];
  const remoteLatched: TopologyComputerNode[] = [];
  const staleExpired: TopologyComputerNode[] = [];
  const staleLastKnownLatched: TopologyComputerNode[] = [];
  const staleRemoteEvidence: TopologyComputerNode[] = [];
  const unknownPeers: TopologyComputerNode[] = [];

  const byId = new Map<number, TopologyComputerNode>(model.members.map((m) => [m.id, m]));
  const originIds = new Set<number>();
  const incidentSet = new Set<string>();

  for (const m of model.members) {
    const kind = classifyEmergencyDisplay(m);
    if (kind === "localLatched") {
      localLatched.push(m);
      if (m.emergencyOriginMemberId !== null) originIds.add(m.emergencyOriginMemberId);
      if (m.emergencyIncidentSequence) incidentSet.add(m.emergencyIncidentSequence);
    } else if (kind === "remoteLatched") {
      remoteLatched.push(m);
      if (m.emergencyOriginMemberId !== null) originIds.add(m.emergencyOriginMemberId);
      if (m.emergencyIncidentSequence) incidentSet.add(m.emergencyIncidentSequence);
    } else if (kind === "staleExpired") {
      staleExpired.push(m);
      if (m.emergencyLastKnownState === "latched") {
        staleLastKnownLatched.push(m);
        if (m.emergencyOriginMemberId !== null) originIds.add(m.emergencyOriginMemberId);
        if (m.emergencyIncidentSequence) incidentSet.add(m.emergencyIncidentSequence);
      }
    } else if (kind === "unknown") {
      unknownPeers.push(m);
    }

    if (m.remoteEvidenceStale || isMemberRemoteEvidenceStale(m)) {
      staleRemoteEvidence.push(m);
    }
  }

  const activeOrigins: RoomEmergencyOriginInfo[] = Array.from(originIds)
    .sort((a, b) => a - b)
    .map((memberId) => ({
      memberId,
      displayName: byId.get(memberId)?.name ?? null,
    }));

  const incidentSequences = Array.from(incidentSet).sort((a, b) => {
    if (a.length !== b.length) return a.length - b.length;
    return a.localeCompare(b);
  });

  const hasRoomWideEstop = localLatched.length > 0 || remoteLatched.length > 0;
  const shouldShowStrip =
    model.isStale ||
    hasRoomWideEstop ||
    staleExpired.length > 0 ||
    staleRemoteEvidence.length > 0;

  return {
    localLatched,
    remoteLatched,
    staleExpired,
    staleLastKnownLatched,
    staleRemoteEvidence,
    unknownPeers,
    activeOrigins,
    incidentSequences,
    hasRoomWideEstop,
    shouldShowStrip,
  };
}

function deriveLocalRobotState(status: CoreStatus, room: RoomStatus): RobotConnectionState {
  if (status.commState === "connected") return "connected";
  if (room.run.reason === "robotLinkLost") return "interrupted";
  if (status.commState === "searching") return "connecting";
  return "disconnected";
}

function deriveLocalRobotMedium(robotState: RobotConnectionState, reportedKind?: "ethernet" | "wifi" | "unknown"): RobotLinkMedium {
  if (robotState === "disconnected") return "none";
  if (reportedKind === "ethernet" || reportedKind === "wifi") return reportedKind;
  return "unknown";
}

function normalizeStation(raw: unknown): number | null {
  if (typeof raw === "number" && Number.isInteger(raw) && raw >= 0 && raw <= 5) {
    return raw;
  }
  return null;
}

function isLocalRoomMember(member: RoomMember, room: RoomStatus): boolean {
  if (room.role === "host") return member.isHost || member.id === 1;
  return room.memberID !== undefined && member.id === room.memberID;
}

function mapViewLinkState(state: "available" | "connecting" | "down" | "protocolConflict"): PeerTransportStatus {
  if (state === "available") return "connected";
  if (state === "connecting") return "degraded";
  return "interrupted";
}

const TRANSPORT_ORDER: PeerTransportKind[] = ["ethernet", "wifi", "bluetooth", "lan"];

/** Deduplicates directed `member.roomLinks` into undirected peer edges without inventing any missing links. */
function buildPeerLinksFromView(view: RoomStateView, forceStale = false): TopologyPeerLink[] {
  const validIds = new Set(view.members.map((m) => m.memberID));
  const edgeMap = new Map<
    string,
    {
      fromId: number;
      toId: number;
      transports: Map<PeerTransportKind, { status: PeerTransportStatus; conflict: boolean }>;
      stale: boolean;
    }
  >();

  const statusRank = (s: PeerTransportStatus): number => (s === "connected" ? 3 : s === "degraded" ? 2 : 1);

  for (const member of view.members) {
    for (const link of member.roomLinks) {
      if (link.peerMemberID === member.memberID || !validIds.has(link.peerMemberID)) continue;
      const fromId = Math.min(member.memberID, link.peerMemberID);
      const toId = Math.max(member.memberID, link.peerMemberID);
      const id = `${fromId}-${toId}`;
      let edge = edgeMap.get(id);
      if (!edge) {
        edge = { fromId, toId, transports: new Map(), stale: view.stale || forceStale };
        edgeMap.set(id, edge);
      }
      if (link.stale || view.stale || forceStale) edge.stale = true;
      const mapped = mapViewLinkState(link.state);
      const isConflict = link.state === "protocolConflict";
      const existing = edge.transports.get(link.kind);
      // Prefer the stricter/more conservative status when endpoints disagree (e.g. local sees down/connecting while stale remote said available).
      if (!existing) {
        edge.transports.set(link.kind, { status: mapped, conflict: isConflict });
      } else {
        const nextStatus = statusRank(mapped) < statusRank(existing.status) ? mapped : existing.status;
        edge.transports.set(link.kind, {
          status: nextStatus,
          conflict: existing.conflict || isConflict,
        });
      }
    }
  }

  return Array.from(edgeMap.entries())
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([id, edge]) => ({
      id,
      fromId: edge.fromId,
      toId: edge.toId,
      transports: Array.from(edge.transports.entries())
        .sort(([a], [b]) => TRANSPORT_ORDER.indexOf(a) - TRANSPORT_ORDER.indexOf(b))
        .map(([kind, entry]) => (entry.conflict ? { kind, status: entry.status, conflict: true } : { kind, status: entry.status })),
      stale: edge.stale,
    }));
}

/**
 * Builds a live topology presentation model strictly from ADR-0031 P5 `RoomStatus.view`
 * (with honest fallback to legacy v1 `RoomStatus.snapshot`) plus local `CoreStatus`.
 * Never fabricates remote OS types, remote robot links, multi-link paths, or unconfirmed E-Stop states.
 */
export function buildLiveRoomTopology(room: RoomStatus, status: CoreStatus): RoomTopologyModel | null {
  const snapshot = room.snapshot;
  const parsedView = parseRoomStateView(room.view);
  const hasActiveView = Boolean(parsedView && parsedView.protocol !== "none" && parsedView.members.length > 0);
  if (!snapshot && !hasActiveView) return null;

  const inActiveStage = room.stage === "hosting" || room.stage === "inRoom";
  const localConfirmedReady = Boolean(room.local?.isReady) && room.ready.consent && inActiveStage;
  const viewerIsHost = room.role === "host";
  const inLobby = (snapshot?.state.kind ?? "lobby") === "lobby";
  const stageStale = room.stage === "hostLost" || room.stage === "rejoining";

  const localRobotState = deriveLocalRobotState(status, room);
  const localRobotLabel = status.team > 0 ? `${status.team}` : undefined;

  const stageKind: RoomTopologyModel["stageKind"] =
    room.stage === "hostLost"
      ? "hostLost"
      : room.stage === "rejoining"
        ? "rejoining"
        : (snapshot?.state.kind ?? "lobby");

  if (hasActiveView && parsedView) {
    const isStale = parsedView.stale || (!viewerIsHost && stageStale);
    const localMemberId = parsedView.localMemberID ?? (viewerIsHost ? 1 : (room.memberID ?? null));
    const isV2 = parsedView.protocol === "msrm-v2";

    const members: TopologyComputerNode[] = parsedView.members.map((vm) => {
      const isLocal = localMemberId !== null && vm.memberID === localMemberId;
      // Fail-closed Ready clearing on host proof loss (#611 for v2, #629 for v1):
      // when `isStale` is true (host unreachable / rejoining / stale view), no node may display Ready.
      const isReady = !isStale && vm.ready
        && (!isLocal || (inActiveStage && room.ready.consent));
      const presenceStale = !isLocal && (isStale || vm.presence.stale || vm.presence.evidence === "staleReport");

      const presenceState: RoomPresenceState = isLocal
        ? "online"
        : presenceStale
          ? "unknown"
          : vm.presence.state;
      const presenceEvidence: RoomEvidenceSource = isLocal
        ? "localDirect"
        : presenceStale
          ? "staleReport"
          : vm.presence.evidence;

      let robotState: RobotConnectionState;
      let robotMedium: RobotLinkMedium;
      let robotEvidence: RoomEvidenceSource;
      let robotStale: boolean;
      if (isLocal) {
        robotState = vm.robot.connection === "connected" ? "connected" : localRobotState;
        robotMedium = deriveLocalRobotMedium(robotState, vm.robot.linkKind);
        robotEvidence = "localDirect";
        robotStale = false;
      } else if (isStale || vm.robot.stale || vm.robot.evidence === "staleReport") {
        robotState = "unknown";
        robotMedium = "unknown";
        robotEvidence = "staleReport";
        robotStale = true;
      } else {
        robotState = vm.robot.connection;
        robotMedium = vm.robot.connection === "disconnected" ? "none" : vm.robot.linkKind;
        robotEvidence = vm.robot.evidence;
        robotStale = false;
      }

      const emergencyStale = !isLocal && (isStale || vm.emergency.stale || vm.emergency.evidence === "staleReport");
      const emergencyState: RoomViewEmergencyState = isLocal
        ? (status.estopLatched || vm.emergency.state === "latched" ? "latched" : "notLatched")
        : emergencyStale
          ? "unknown"
          : vm.emergency.state;
      const emergencyEvidence: RoomEvidenceSource = isLocal
        ? "localDirect"
        : emergencyStale
          ? "staleReport"
          : vm.emergency.evidence;
      const emergencyOriginMemberId = isLocal
        ? (emergencyState === "latched" ? (vm.emergency.originMemberID ?? localMemberId) : null)
        : vm.emergency.originMemberID;
      const emergencyLastKnownState = isLocal
        ? (vm.emergency.lastKnownState ?? (emergencyState === "latched" ? "latched" : "notLatched"))
        : vm.emergency.lastKnownState;
      const remoteEvidenceStale = !isLocal && (presenceStale || robotStale || emergencyStale);

      return {
        id: vm.memberID,
        deviceID: vm.device.deviceID,
        name: vm.device.displayName,
        isHost: vm.isHost,
        isLocal,
        isSimulated: false,
        platform: classifyPlatformFromOS(vm.device.os),
        osFamily: vm.device.os.family,
        osVersion: vm.device.os.version,
        osDistribution: vm.device.os.distribution,
        station: normalizeStation(vm.station),
        isReady,
        roomConnected: presenceState === "online",
        presenceState,
        presenceEvidence,
        presenceStale,
        remoteEvidenceStale,
        robotState,
        robotMedium,
        robotEvidence,
        robotStale,
        robotLabel: isLocal ? localRobotLabel : undefined,
        emergencyState,
        emergencyEvidence,
        emergencyStale,
        emergencyOriginMemberId,
        emergencyIncidentSequence: vm.emergency.incidentSequence,
        emergencyLastKnownState,
        updatedAtMs: vm.presence.updatedAtMs ?? parsedView.updatedAtMs,
      };
    });

    const peerLinks = buildPeerLinksFromView(parsedView, isStale);
    const dataSource: RoomTopologyModel["dataSource"] =
      parsedView.source === "v2Authority"
        ? "v2Authority"
        : parsedView.source === "v1Bridge"
          ? "v1Bridge"
          : "unavailable";

    return {
      isSimulatedPreview: false,
      protocolVersion: parsedView.protocol,
      roomID: parsedView.roomID,
      roomCode: parsedView.roomCode || snapshot?.roomCode || room.roomCode || "------",
      revision: parsedView.revision,
      dataSource,
      updatedAtMs: parsedView.updatedAtMs,
      isStale,
      stageKind,
      localMemberId,
      viewerIsHost,
      canAssignStations: viewerIsHost && inActiveStage && inLobby,
      canUnassignStations: isV2 && viewerIsHost && inActiveStage && inLobby,
      canKickMembers: viewerIsHost && inActiveStage,
      members,
      peerLinks,
    };
  }

  // Legacy fallback: ADR-0024 v1 RoomStatus without `room.view`.
  if (!snapshot) return null;
  const localMemberId = viewerIsHost ? 1 : (room.memberID ?? null);
  const isStale = !viewerIsHost && stageStale;
  const localRobotMedium = deriveLocalRobotMedium(localRobotState);

  const members: TopologyComputerNode[] = snapshot.members.map((rawMember) => {
    const isLocal = isLocalRoomMember(rawMember, room);
    const station = normalizeStation(rawMember.station);
    const isReady = !isStale && (isLocal ? localConfirmedReady : rawMember.isReady);
    const presenceState: RoomPresenceState = isLocal
      ? "online"
      : isStale
        ? "unknown"
        : rawMember.isConnected
          ? "online"
          : "offline";
    const presenceEvidence: RoomEvidenceSource = isLocal
      ? "localDirect"
      : isStale
        ? "staleReport"
        : "hostReport";

    return {
      id: rawMember.id,
      deviceID: null,
      name: rawMember.name,
      isHost: rawMember.isHost || rawMember.id === 1,
      isLocal,
      isSimulated: false,
      platform: "unknown",
      osFamily: "unknown",
      osVersion: null,
      osDistribution: null,
      station,
      isReady,
      roomConnected: presenceState === "online",
      presenceState,
      presenceEvidence,
      presenceStale: !isLocal && isStale,
      remoteEvidenceStale: !isLocal && isStale,
      robotState: isLocal ? localRobotState : "unknown",
      robotMedium: isLocal ? localRobotMedium : "unknown",
      robotEvidence: isLocal ? "localDirect" : isStale ? "staleReport" : "unavailable",
      robotStale: !isLocal && isStale,
      robotLabel: isLocal ? localRobotLabel : undefined,
      emergencyState: isLocal ? (status.estopLatched ? "latched" : "notLatched") : "unknown",
      emergencyEvidence: isLocal ? "localDirect" : isStale ? "staleReport" : "unavailable",
      emergencyStale: !isLocal && isStale,
      emergencyOriginMemberId: isLocal && status.estopLatched ? localMemberId : null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: isLocal ? (status.estopLatched ? "latched" : "notLatched") : null,
      updatedAtMs: null,
    };
  });

  const host = members.find((m) => m.isHost);
  const peerLinks: TopologyPeerLink[] = host
    ? members
      .filter((m) => m.id !== host.id)
      .map((member) => {
        let linkStatus: PeerTransportStatus = member.presenceState === "online" ? "connected" : "interrupted";
        if (member.isLocal && room.stage === "rejoining") linkStatus = "degraded";
        if (member.isLocal && room.stage === "hostLost") linkStatus = "interrupted";
        if (member.isLocal && (room.link === "connecting" || room.link === "waiting")) {
          linkStatus = room.stage === "hostLost" ? "interrupted" : "degraded";
        }
        return {
          id: `${host.id}-${member.id}`,
          fromId: host.id,
          toId: member.id,
          transports: [{ kind: "lan", status: linkStatus }],
          stale: isStale,
        };
      })
    : [];

  return {
    isSimulatedPreview: false,
    protocolVersion: "msrm-v1",
    roomID: null,
    roomCode: snapshot.roomCode || room.roomCode || "------",
    revision: "0",
    dataSource: "v1Bridge",
    updatedAtMs: null,
    isStale,
    stageKind,
    localMemberId,
    viewerIsHost,
    canAssignStations: viewerIsHost && inActiveStage && inLobby,
    canUnassignStations: false,
    canKickMembers: viewerIsHost && inActiveStage,
    members,
    peerLinks,
  };
}

// ============================================================================
// Deterministic Geometry & Non-Overlapping Layout Engine
// ============================================================================

export interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface Point {
  x: number;
  y: number;
}

export interface PositionedSlot {
  station: number;
  alliance: "red" | "blue";
  rect: Rect;
  center: Point;
  occupantId: number | null;
}

export interface PositionedComputer {
  member: TopologyComputerNode;
  rect: Rect;
  center: Point;
  robotRect: Rect;
  robotCenter: Point;
  robotLineStart: Point;
  robotLineEnd: Point;
  robotBadgeCenter: Point;
}

export interface PositionedPeerLink {
  link: TopologyPeerLink;
  from: Point;
  to: Point;
  control: Point;
  badgeRect: Rect;
  badgeCenter: Point;
  overallStatus: PeerTransportStatus;
}

export interface RoomTopologyLayoutResult {
  mode: "wide" | "narrow";
  width: number;
  height: number;
  circleCenter: Point;
  circleRadius: number;
  redAllianceRect: Rect;
  blueAllianceRect: Rect;
  slots: PositionedSlot[];
  computers: PositionedComputer[];
  peerLinks: PositionedPeerLink[];
}

function clamp(value: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, value));
}

function quadPoint(p0: Point, pc: Point, p1: Point, t: number): Point {
  const u = 1 - t;
  return {
    x: u * u * p0.x + 2 * u * t * pc.x + t * t * p1.x,
    y: u * u * p0.y + 2 * u * t * pc.y + t * t * p1.y,
  };
}

export function rectsOverlap(a: Rect, b: Rect, padding = 0): boolean {
  return (
    a.x - padding < b.x + b.w &&
    a.x + a.w + padding > b.x &&
    a.y - padding < b.y + b.h &&
    a.y + a.h + padding > b.y
  );
}

/** Deterministic angles around the unassigned dashed circle (radians, -PI/2 = 12 o'clock). */
function unassignedAngles(count: number): number[] {
  switch (count) {
    case 0:
      return [];
    case 1:
      return [-Math.PI / 2];
    case 2:
      return [-Math.PI / 2, Math.PI / 2];
    case 3:
      return [-Math.PI / 2, Math.PI / 6, (5 * Math.PI) / 6];
    case 4:
      return [(-3 * Math.PI) / 4, -Math.PI / 4, Math.PI / 4, (3 * Math.PI) / 4];
    case 5:
      return [
        -Math.PI / 2,
        -Math.PI / 2 + (2 * Math.PI) / 5,
        -Math.PI / 2 + (4 * Math.PI) / 5,
        -Math.PI / 2 + (6 * Math.PI) / 5,
        -Math.PI / 2 + (8 * Math.PI) / 5,
      ];
    default:
      // 6 computers: hexagon with top & bottom vertices (-90°, -30°, +30°, +90°, +150°, -150°)
      return Array.from({ length: count }, (_, idx) => -Math.PI / 2 + (idx * 2 * Math.PI) / count);
  }
}

/** Computes a point on the boundary of `rect` moving from its center toward `target`. */
function borderAnchor(rect: Rect, target: Point): Point {
  const cx = rect.x + rect.w / 2;
  const cy = rect.y + rect.h / 2;
  const dx = target.x - cx;
  const dy = target.y - cy;
  if (Math.abs(dx) < 0.001 && Math.abs(dy) < 0.001) return { x: cx, y: cy };
  const hw = rect.w / 2;
  const hh = rect.h / 2;
  const tx = Math.abs(dx) > 0.001 ? hw / Math.abs(dx) : Number.POSITIVE_INFINITY;
  const ty = Math.abs(dy) > 0.001 ? hh / Math.abs(dy) : Number.POSITIVE_INFINITY;
  const t = Math.min(tx, ty);
  return { x: cx + dx * t, y: cy + dy * t };
}

/** Computes visible badge width based on how many icons are rendered on a peer link pill. */
function peerBadgeSize(link: TopologyPeerLink): { w: number; h: number } {
  const shownCount = Math.max(1, link.transports.length);
  return {
    w: 14 + shownCount * 15,
    h: 20,
  };
}

export function overallPeerLinkStatus(transports: PeerTransport[]): PeerTransportStatus {
  if (transports.some((tr) => tr.status === "connected")) return "connected";
  if (transports.some((tr) => tr.status === "degraded")) return "degraded";
  return "interrupted";
}

/**
 * Pure deterministic layout engine shared by rendering and geometric non-overlap tests.
 * Produces crisp, legible positions for 1–6 computers across narrow (>= 420px), standard (~820px),
 * and wide (>= 1080px) containers without shrinking text or overlapping icons/labels.
 */
export function computeRoomTopologyLayout(model: RoomTopologyModel, containerWidth: number): RoomTopologyLayoutResult {
  const safeWidth = Math.max(440, Math.round(containerWidth));
  const mode: "wide" | "narrow" = safeWidth >= 700 ? "wide" : "narrow";

  // Sort unassigned deterministically: host first (12 o'clock), then ascending id so peer fan rays never cross.
  const unassigned = [...model.members]
    .filter((m) => m.station === null)
    .sort((a, b) => {
      if (a.isHost !== b.isHost) return a.isHost ? -1 : 1;
      return a.id - b.id;
    });
  const assignedByStation = new Map<number, TopologyComputerNode>();
  for (const member of model.members) {
    if (member.station !== null && !assignedByStation.has(member.station)) {
      assignedByStation.set(member.station, member);
    }
  }

  const robotW = mode === "wide" ? (safeWidth >= 820 ? 54 : 50) : 50;
  const robotH = 26;

  let width = safeWidth;
  let height: number;
  let circleCenter: Point;
  let circleRadius: number;
  let redAllianceRect: Rect;
  let blueAllianceRect: Rect;
  let circleNodeW: number;
  let circleNodeH: number;
  let slotNodeW: number;
  let slotNodeH: number;
  let outerRobotGap: number;

  if (mode === "wide") {
    const compactWide = safeWidth < 810;
    const outerPad = compactWide ? 6 : 8;
    outerRobotGap = compactWide ? 28 : 34;
    const allianceW = compactWide ? 116 : safeWidth >= 1020 ? 144 : 128;
    const allianceH = 356;
    height = 468;
    const allianceTop = Math.round((height - allianceH) / 2);

    const redX = outerPad + robotW + outerRobotGap;
    const blueX = width - outerPad - robotW - outerRobotGap - allianceW;
    redAllianceRect = { x: redX, y: allianceTop, w: allianceW, h: allianceH };
    blueAllianceRect = { x: blueX, y: allianceTop, w: allianceW, h: allianceH };

    const centerLeft = redAllianceRect.x + redAllianceRect.w;
    const centerRight = blueAllianceRect.x;
    const centerW = centerRight - centerLeft;

    circleCenter = {
      x: Math.round((centerLeft + centerRight) / 2),
      y: Math.round(height / 2),
    };
    circleNodeW = compactWide ? 96 : safeWidth >= 1020 ? 122 : 108;
    circleNodeH = 48;
    slotNodeW = allianceW - 12;
    slotNodeH = 62;

    // Circle radius sized so 6 nodes (h=48 -> 0.5*R >= 54 -> R >= 108) + outside robots stay clear of both alliance rects.
    const maxRByWidth = Math.floor((centerW / 2 - circleNodeW / 2 - 12) / 0.87);
    const minRFor6 = Math.ceil((circleNodeH + 6) / 0.5);
    circleRadius = clamp(Math.min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), Math.min(minRFor6, 102), 124);
    if (centerW >= 360) {
      circleRadius = clamp(Math.min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), minRFor6, 124);
    }
  } else {
    // Narrow stacked mode: circle pool on top (full width), Red & Blue vertical rectangles side-by-side below.
    const outerPad = 8;
    outerRobotGap = 28;
    circleNodeW = safeWidth >= 520 ? 104 : 96;
    circleNodeH = 46;
    circleRadius = clamp(Math.floor((safeWidth - 150) / 3.3), 102, 114);
    const topBandHeight = Math.max(418, Math.round(circleRadius * 2 + robotH * 2 + 132));
    circleCenter = {
      x: Math.round(safeWidth / 2),
      y: Math.round(topBandHeight / 2),
    };

    const columnGap = 12;
    const halfW = Math.floor((safeWidth - outerPad * 2 - columnGap) / 2);
    const allianceW = Math.max(114, halfW - robotW - outerRobotGap);
    const allianceH = 316;
    const allianceTop = topBandHeight + 14;

    redAllianceRect = {
      x: outerPad + robotW + outerRobotGap,
      y: allianceTop,
      w: allianceW,
      h: allianceH,
    };
    blueAllianceRect = {
      x: safeWidth - outerPad - robotW - outerRobotGap - allianceW,
      y: allianceTop,
      w: allianceW,
      h: allianceH,
    };
    slotNodeW = allianceW - 10;
    slotNodeH = 56;
    height = allianceTop + allianceH + 14;
  }

  // Build 6 alliance slots (3 inside Red, 3 inside Blue).
  const slots: PositionedSlot[] = [];
  const buildSlotsFor = (alliance: "red" | "blue", rect: Rect, baseStation: number) => {
    const headerH = 34;
    const padX = 7;
    const padBottom = 10;
    const slotGap = 10;
    const innerH = rect.h - headerH - padBottom;
    const slotH = Math.floor((innerH - slotGap * 2) / 3);
    const slotW = rect.w - padX * 2;
    for (let i = 0; i < 3; i += 1) {
      const station = baseStation + i;
      const sx = rect.x + padX;
      const sy = rect.y + headerH + i * (slotH + slotGap);
      slots.push({
        station,
        alliance,
        rect: { x: sx, y: sy, w: slotW, h: slotH },
        center: { x: sx + slotW / 2, y: sy + slotH / 2 },
        occupantId: assignedByStation.get(station)?.id ?? null,
      });
    }
  };
  buildSlotsFor("red", redAllianceRect, 0);
  buildSlotsFor("blue", blueAllianceRect, 3);

  const slotByStation = new Map<number, PositionedSlot>(slots.map((s) => [s.station, s]));

  // Position every computer node + its robot chip + robot dashed line.
  const computers: PositionedComputer[] = [];
  const computerById = new Map<number, PositionedComputer>();

  // 1) Unassigned computers along the dashed circle, robots strictly outside the circle.
  const angles = unassignedAngles(unassigned.length);
  const centerZoneMinX = mode === "wide" ? redAllianceRect.x + redAllianceRect.w + 10 : 8;
  const centerZoneMaxX = mode === "wide" ? blueAllianceRect.x - 10 : width - 8;

  unassigned.forEach((member, idx) => {
    const angle = angles[idx];
    const cosA = Math.cos(angle);
    const sinA = Math.sin(angle);
    const cx = Math.round(circleCenter.x + circleRadius * cosA);
    const cy = Math.round(circleCenter.y + circleRadius * sinA);
    const rect: Rect = {
      x: Math.round(cx - circleNodeW / 2),
      y: Math.round(cy - circleNodeH / 2),
      w: circleNodeW,
      h: circleNodeH,
    };

    // Place robot radially outside the circle; for side vertices on tight wide widths,
    // fan slightly toward top/bottom corner pockets so robots never touch alliance rectangles or sibling nodes.
    let rx: number;
    let ry: number;
    const radialDist = circleRadius + (Math.abs(cosA) < 0.2 ? 76 : 86);
    if (Math.abs(cosA) < 0.15) {
      rx = cx;
      ry = Math.round(circleCenter.y + Math.sign(sinA) * (circleRadius + circleNodeH / 2 + 34 + robotH / 2));
      ry = Math.round(clamp(ry, 12 + robotH / 2, height - 12 - robotH / 2));
    } else if (Math.abs(sinA) < 0.15) {
      // Exact left/right (4-node layout): push straight out with safe clamp
      rx = Math.round(
        clamp(
          circleCenter.x + Math.sign(cosA) * (circleRadius + circleNodeW / 2 + 36 + robotW / 2),
          centerZoneMinX + robotW / 2,
          centerZoneMaxX - robotW / 2,
        ),
      );
      ry = cy;
    } else {
      // Corner vertices (3, 5, 6 nodes): push diagonally into open quadrant outside the circle
      const signX = Math.sign(cosA);
      const signY = Math.sign(sinA);
      const desiredRx = circleCenter.x + cosA * radialDist;
      const clampedRx = clamp(desiredRx, centerZoneMinX + robotW / 2, centerZoneMaxX - robotW / 2);
      const desiredRy = circleCenter.y + sinA * radialDist;
      // Ensure clear vertical separation above/below the computer card when horizontally tightened
      const minClearY = signY < 0
        ? rect.y - 16 - robotH / 2
        : rect.y + rect.h + 16 + robotH / 2;
      const fannedRy = signY < 0 ? Math.min(desiredRy, minClearY) : Math.max(desiredRy, minClearY);
      rx = Math.round(clampedRx);
      ry = Math.round(clamp(fannedRy, 12 + robotH / 2, height - 12 - robotH / 2));
      // If horizontal room is generous, move robot slightly farther outward so the dashed line stays crisp.
      const extraOutX = signX > 0
        ? Math.min(18, centerZoneMaxX - robotW / 2 - rx)
        : Math.min(18, rx - (centerZoneMinX + robotW / 2));
      if (extraOutX > 0) {
        rx = Math.round(rx + signX * extraOutX);
      }
    }

    const robotRect: Rect = {
      x: Math.round(rx - robotW / 2),
      y: Math.round(ry - robotH / 2),
      w: robotW,
      h: robotH,
    };
    const robotCenter = { x: rx, y: ry };
    const lineStart = borderAnchor(rect, robotCenter);
    const lineEnd = borderAnchor(robotRect, { x: cx, y: cy });
    const robotBadgeCenter = {
      x: Math.round((lineStart.x + lineEnd.x) / 2),
      y: Math.round((lineStart.y + lineEnd.y) / 2),
    };

    const positioned: PositionedComputer = {
      member,
      rect,
      center: { x: cx, y: cy },
      robotRect,
      robotCenter,
      robotLineStart: lineStart,
      robotLineEnd: lineEnd,
      robotBadgeCenter,
    };
    computers.push(positioned);
    computerById.set(member.id, positioned);
  });

  // 2) Assigned computers inside Red/Blue slots, robots strictly outside the alliance rectangle.
  for (const member of model.members) {
    if (member.station === null) continue;
    const slot = slotByStation.get(member.station);
    if (!slot) continue;
    const nodeW = Math.min(slotNodeW, slot.rect.w - 4);
    const nodeH = Math.min(slotNodeH, slot.rect.h - 14);
    const cx = Math.round(slot.center.x);
    const cy = Math.round(slot.rect.y + slot.rect.h - nodeH / 2 - 4);
    const rect: Rect = {
      x: Math.round(cx - nodeW / 2),
      y: Math.round(cy - nodeH / 2),
      w: nodeW,
      h: nodeH,
    };

    const isRed = slot.alliance === "red";
    const rx = isRed
      ? Math.round(redAllianceRect.x - outerRobotGap - robotW / 2)
      : Math.round(blueAllianceRect.x + blueAllianceRect.w + outerRobotGap + robotW / 2);
    const ry = cy;
    const robotRect: Rect = {
      x: Math.round(rx - robotW / 2),
      y: Math.round(ry - robotH / 2),
      w: robotW,
      h: robotH,
    };
    const robotCenter = { x: rx, y: ry };
    const lineStart = isRed
      ? { x: rect.x, y: cy }
      : { x: rect.x + rect.w, y: cy };
    const lineEnd = isRed
      ? { x: robotRect.x + robotRect.w, y: ry }
      : { x: robotRect.x, y: ry };
    const robotBadgeCenter = {
      x: Math.round((lineStart.x + lineEnd.x) / 2),
      y: Math.round((lineStart.y + lineEnd.y) / 2),
    };

    const positioned: PositionedComputer = {
      member,
      rect,
      center: { x: cx, y: cy },
      robotRect,
      robotCenter,
      robotLineStart: lineStart,
      robotLineEnd: lineEnd,
      robotBadgeCenter,
    };
    computers.push(positioned);
    computerById.set(member.id, positioned);
  }

  // 3) Peer-to-peer links with lane-separated curves and deterministic non-overlapping badge placement.
  const peerLinks: PositionedPeerLink[] = [];
  const validLinks = model.peerLinks.filter(
    (link) => computerById.has(link.fromId) && computerById.has(link.toId) && link.fromId !== link.toId,
  );

  // Obstacles that link badges must never collide with: all computer cards, robot chips, and robot medium badges.
  const fixedObstacles: Rect[] = [];
  for (const c of computers) {
    fixedObstacles.push(c.rect);
    fixedObstacles.push(c.robotRect);
    fixedObstacles.push({
      x: c.robotBadgeCenter.x - 11,
      y: c.robotBadgeCenter.y - 11,
      w: 22,
      h: 22,
    });
  }

  // Precompute cross-arena link index for gentle vertical fan separation.
  const crossLinks = validLinks.filter((l) => {
    const a = computerById.get(l.fromId)!.member;
    const b = computerById.get(l.toId)!.member;
    return a.station !== null && b.station !== null && (a.station < 3) !== (b.station < 3);
  });

  validLinks.forEach((link, idx) => {
    const a = computerById.get(link.fromId)!;
    const b = computerById.get(link.toId)!;
    const aStation = a.member.station;
    const bStation = b.member.station;
    const bothUnassigned = aStation === null && bStation === null;
    const sameRed = aStation !== null && bStation !== null && aStation < 3 && bStation < 3;
    const sameBlue = aStation !== null && bStation !== null && aStation >= 3 && bStation >= 3;
    const crossArena = aStation !== null && bStation !== null && !sameRed && !sameBlue;

    let fromAnchor = borderAnchor(a.rect, b.center);
    let toAnchor = borderAnchor(b.rect, a.center);
    let control: Point = {
      x: (fromAnchor.x + toAnchor.x) / 2,
      y: (fromAnchor.y + toAnchor.y) / 2,
    };
    let badgeT = 0.5;

    if (bothUnassigned) {
      // Pull chord gently toward circle center so adjacent arcs bow neatly inside the ring.
      const midX = (fromAnchor.x + toAnchor.x) / 2;
      const midY = (fromAnchor.y + toAnchor.y) / 2;
      const dx = a.center.x - b.center.x;
      const dy = a.center.y - b.center.y;
      const dist = Math.hypot(dx, dy);
      const pull = dist < circleRadius * 1.4 ? 0.34 : 0.08;
      control = {
        x: Math.round(midX + (circleCenter.x - midX) * pull),
        y: Math.round(midY + (circleCenter.y - midY) * pull),
      };
      // Stagger radial t along the fan from Host so 5 badges occupy distinct horizontal bands.
      const toAngle = Math.atan2(b.center.y - circleCenter.y, b.center.x - circleCenter.x);
      const deg = (toAngle * 180) / Math.PI;
      if (Math.abs(deg - 90) < 20) {
        badgeT = 0.56;
      } else if (deg > 0 && deg < 180) {
        badgeT = 0.60;
      } else {
        badgeT = 0.48;
      }
    } else if (sameRed || sameBlue) {
      // Route along the inner edge facing the center arena so Red 1 -> Red 3 never cuts through Red 2!
      const dir = sameRed ? 1 : -1;
      fromAnchor = {
        x: sameRed ? a.rect.x + a.rect.w : a.rect.x,
        y: a.center.y,
      };
      toAnchor = {
        x: sameBlue ? b.rect.x : b.rect.x + b.rect.w,
        y: b.center.y,
      };
      const slotSpan = Math.abs((aStation ?? 0) - (bStation ?? 0));
      const bow = mode === "wide"
        ? (slotSpan >= 2 ? 78 : 34)
        : (slotSpan >= 2 ? 32 : 16);
      control = {
        x: Math.round((fromAnchor.x + toAnchor.x) / 2 + dir * bow),
        y: Math.round((fromAnchor.y + toAnchor.y) / 2),
      };
      badgeT = 0.5;
    } else if (crossArena) {
      const crossIdx = crossLinks.indexOf(link);
      fromAnchor = {
        x: aStation! < 3 ? a.rect.x + a.rect.w : a.rect.x,
        y: a.center.y,
      };
      toAnchor = {
        x: bStation! < 3 ? b.rect.x + b.rect.w : b.rect.x,
        y: b.center.y,
      };
      // Avoid slicing through unassigned computers sitting on the circle by picking a clear vertical lane.
      const baseMidX = (fromAnchor.x + toAnchor.x) / 2;
      const baseMidY = (fromAnchor.y + toAnchor.y) / 2;
      const baseLane = (crossIdx - (crossLinks.length - 1) / 2) * 28;
      const tryOffsets = [baseLane, baseLane + 44, baseLane - 44, baseLane + 86, baseLane - 86, baseLane + 128, baseLane - 128];
      let chosenCtrl: Point = { x: Math.round(baseMidX), y: Math.round(baseMidY + baseLane) };
      for (const off of tryOffsets) {
        const ctrlCand = { x: Math.round(baseMidX), y: Math.round(clamp(baseMidY + off, 24, height - 24)) };
        const hitsComputer = [0.25, 0.38, 0.5, 0.62, 0.75].some((tSample) => {
          const p = quadPoint(fromAnchor, ctrlCand, toAnchor, tSample);
          const probe: Rect = { x: p.x - 4, y: p.y - 4, w: 8, h: 8 };
          return computers.some((c) => c.member.id !== a.member.id && c.member.id !== b.member.id && rectsOverlap(probe, c.rect, 4));
        });
        if (!hitsComputer) {
          chosenCtrl = ctrlCand;
          break;
        }
      }
      control = chosenCtrl;
      badgeT = clamp(0.46 + (crossIdx % 3) * 0.06, 0.36, 0.66);
    } else {
      // One assigned, one unassigned: route from the inner edge of the assigned slot to the circle node.
      if (aStation !== null) {
        fromAnchor = {
          x: aStation < 3 ? a.rect.x + a.rect.w : a.rect.x,
          y: a.center.y,
        };
      }
      if (bStation !== null) {
        toAnchor = {
          x: bStation < 3 ? b.rect.x + b.rect.w : b.rect.x,
          y: b.center.y,
        };
      }
      const spread = ((idx % 3) - 1) * 18;
      control = {
        x: Math.round((fromAnchor.x + toAnchor.x) / 2),
        y: Math.round((fromAnchor.y + toAnchor.y) / 2 + spread),
      };
      badgeT = 0.5;
    }

    const size = peerBadgeSize(link);
    const idealCenter = quadPoint(fromAnchor, control, toAnchor, badgeT);
    const badgeRect: Rect = {
      x: Math.round(idealCenter.x - size.w / 2),
      y: Math.round(idealCenter.y - size.h / 2),
      w: size.w,
      h: size.h,
    };

    peerLinks.push({
      link,
      from: fromAnchor,
      to: toAnchor,
      control,
      badgeRect,
      badgeCenter: { x: Math.round(idealCenter.x), y: Math.round(idealCenter.y) },
      overallStatus: overallPeerLinkStatus(link.transports),
    });
  });

  // Deterministic 2D collision resolution for peer link badges:
  // Keeps every badge seated directly ON its quadratic curve (by adjusting `control` so B(0.5) == badgeCenter)
  // while guaranteeing zero overlap with computer cards, robot chips, robot badges, and sibling peer badges.
  const placedBadgeRects: Rect[] = [];
  for (const pl of peerLinks) {
    const size = { w: pl.badgeRect.w, h: pl.badgeRect.h };
    const aNode = computerById.get(pl.link.fromId)!;
    const bNode = computerById.get(pl.link.toId)!;
    const bothUnassigned = aNode.member.station === null && bNode.member.station === null;

    const candidates: Point[] = [];
    const ts = [0.5, 0.44, 0.56, 0.38, 0.62, 0.32, 0.68];
    const offsets = [0, 12, -12, 22, -22, 34, -34];
    const chordDx = pl.to.x - pl.from.x;
    const chordDy = pl.to.y - pl.from.y;
    const chordLen = Math.max(1, Math.hypot(chordDx, chordDy));
    let nx = -chordDy / chordLen;
    let ny = chordDx / chordLen;
    // For unassigned circle links, orient positive normal inward toward circle center so badges stay inside the ring!
    if (bothUnassigned) {
      const midX = (pl.from.x + pl.to.x) / 2;
      const midY = (pl.from.y + pl.to.y) / 2;
      if (nx * (circleCenter.x - midX) + ny * (circleCenter.y - midY) < 0) {
        nx = -nx;
        ny = -ny;
      }
    }

    // Prefer inside-circle candidates first for bothUnassigned links.
    for (const off of offsets) {
      for (const t of ts) {
        const base = quadPoint(pl.from, pl.control, pl.to, t);
        candidates.push({ x: base.x + nx * off, y: base.y + ny * off });
      }
    }

    const isClear = (r: Rect, requireInsideRing: boolean): boolean => {
      if (r.x < 4 || r.y < 4 || r.x + r.w > width - 4 || r.y + r.h > height - 4) return false;
      if (requireInsideRing) {
        const cx = r.x + r.w / 2;
        const cy = r.y + r.h / 2;
        if (Math.hypot(cx - circleCenter.x, cy - circleCenter.y) > circleRadius - 8) return false;
      }
      for (const obs of fixedObstacles) {
        if (rectsOverlap(r, obs, 3)) return false;
      }
      for (const other of placedBadgeRects) {
        if (rectsOverlap(r, other, 4)) return false;
      }
      return true;
    };

    let chosen: Rect | null = null;
    if (bothUnassigned) {
      for (const pt of candidates) {
        const candidateRect: Rect = {
          x: Math.round(pt.x - size.w / 2),
          y: Math.round(pt.y - size.h / 2),
          w: size.w,
          h: size.h,
        };
        if (isClear(candidateRect, true)) {
          chosen = candidateRect;
          break;
        }
      }
    }
    if (!chosen) {
      for (const pt of candidates) {
        const candidateRect: Rect = {
          x: Math.round(pt.x - size.w / 2),
          y: Math.round(pt.y - size.h / 2),
          w: size.w,
          h: size.h,
        };
        if (isClear(candidateRect, false)) {
          chosen = candidateRect;
          break;
        }
      }
    }

    if (!chosen) {
      const origin = pl.badgeCenter;
      outer: for (let radius = 8; radius <= 120; radius += 8) {
        for (let step = 0; step < 16; step += 1) {
          const theta = (step * Math.PI * 2) / 16;
          const rx = Math.round(origin.x + Math.cos(theta) * radius - size.w / 2);
          const ry = Math.round(origin.y + Math.sin(theta) * radius - size.h / 2);
          const r: Rect = { x: rx, y: ry, w: size.w, h: size.h };
          if (isClear(r, false)) {
            chosen = r;
            break outer;
          }
        }
      }
    }

    if (chosen) {
      pl.badgeRect = chosen;
      pl.badgeCenter = {
        x: Math.round(chosen.x + chosen.w / 2),
        y: Math.round(chosen.y + chosen.h / 2),
      };
      // Re-anchor quadratic control point so the dashed curve passes directly through badgeCenter at t=0.5!
      pl.control = {
        x: Math.round(2 * pl.badgeCenter.x - (pl.from.x + pl.to.x) / 2),
        y: Math.round(2 * pl.badgeCenter.y - (pl.from.y + pl.to.y) / 2),
      };
    }
    placedBadgeRects.push(pl.badgeRect);
  }

  return {
    mode,
    width,
    height,
    circleCenter,
    circleRadius,
    redAllianceRect,
    blueAllianceRect,
    slots,
    computers,
    peerLinks,
  };
}

// ============================================================================
// Isolated Simulation Fixtures (Explicitly Marked Preview Mode & Tests ONLY)
// ============================================================================

export type TopologyPreviewScenarioId =
  | "oneHostUnassigned"
  | "sixAllUnassigned"
  | "sixPartiallyAssigned"
  | "sixFullyAssigned"
  | "linkDropAndRobotFaults"
  | "v2EmergencyAndStale"
  | "memberPerspective";

export interface TopologyPreviewScenarioMeta {
  id: TopologyPreviewScenarioId;
  label: string;
  description: string;
}

export const TOPOLOGY_PREVIEW_SCENARIOS: TopologyPreviewScenarioMeta[] = [
  {
    id: "sixAllUnassigned",
    label: "6 台全部未分配",
    description: "6 台不同系统电脑沿虚线圆圈排列，房主不默认红 1，展示三路/双路/单路通信与圆外机器人。",
  },
  {
    id: "sixPartiallyAssigned",
    label: "6 台部分分配",
    description: "部分电脑移入红蓝联盟，其余留在圆圈上，验证跨区域连线与机器人外侧布局。",
  },
  {
    id: "sixFullyAssigned",
    label: "6 台全部分配",
    description: "红 1–3 与蓝 1–3 满员落位，验证 6 车满员时线条、多路图标与文字零遮挡。",
  },
  {
    id: "linkDropAndRobotFaults",
    label: "链路中断与机器人状态",
    description: "演示以太网拔线后 Wi-Fi/蓝牙续传、整链中断，以及未连接/连接中/已连接/中断/未知五类机器人状态。",
  },
  {
    id: "v2EmergencyAndStale",
    label: "急停锁存与过期未知",
    description: "演示本机急停锁存、已收到远端锁存报告、最后已知状态过期与对端状态未知（不显示未经确认的全场已停止）。",
  },
  {
    id: "oneHostUnassigned",
    label: "单机建房（未分配）",
    description: "房主刚创建房间时仅本机在圆圈上，不默认占红 1，机器人未连接。",
  },
  {
    id: "memberPerspective",
    label: "普通成员视角",
    description: "非房主只读视角：查看全部电脑、联盟与链路，不可拖拽/修改他人站位或踢人。",
  },
];

function makeBaseSixMembers(): TopologyComputerNode[] {
  return [
    {
      id: 1,
      deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
      name: "MacBook Pro",
      isHost: true,
      isLocal: true,
      isSimulated: true,
      platform: "macOS",
      osFamily: "macOS",
      osVersion: "26.2",
      osDistribution: null,
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "localDirect",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "connected",
      robotMedium: "ethernet",
      robotEvidence: "localDirect",
      robotStale: false,
      robotLabel: "1234",
      emergencyState: "notLatched",
      emergencyEvidence: "localDirect",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: "notLatched",
      updatedAtMs: "1766900000100",
    },
    {
      id: 2,
      deviceID: "a1b2c3d4-1111-4222-8333-444455556666",
      name: "Pit-Win11",
      isHost: false,
      isLocal: false,
      isSimulated: true,
      platform: "windows11",
      osFamily: "windows",
      osVersion: "10.0.22631",
      osDistribution: null,
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "freshHeartbeat",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "connected",
      robotMedium: "wifi",
      robotEvidence: "hostReport",
      robotStale: false,
      robotLabel: "254",
      emergencyState: "notLatched",
      emergencyEvidence: "hostReport",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: "notLatched",
      updatedAtMs: "1766900000100",
    },
    {
      id: 3,
      deviceID: "b2c3d4e5-2222-4333-8444-555566667777",
      name: "Driver-Win10",
      isHost: false,
      isLocal: false,
      isSimulated: true,
      platform: "windows10",
      osFamily: "windows",
      osVersion: "10.0.19045",
      osDistribution: null,
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "freshHeartbeat",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "connecting",
      robotMedium: "wifi",
      robotEvidence: "hostReport",
      robotStale: false,
      robotLabel: "1678",
      emergencyState: "notLatched",
      emergencyEvidence: "hostReport",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: "notLatched",
      updatedAtMs: "1766900000100",
    },
    {
      id: 4,
      deviceID: "c3d4e5f6-3333-4444-8555-666677778888",
      name: "Field-Ubuntu",
      isHost: false,
      isLocal: false,
      isSimulated: true,
      platform: "ubuntu",
      osFamily: "linux",
      osVersion: "24.04",
      osDistribution: "ubuntu",
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "freshHeartbeat",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "disconnected",
      robotMedium: "none",
      robotEvidence: "hostReport",
      robotStale: false,
      robotLabel: "971",
      emergencyState: "notLatched",
      emergencyEvidence: "hostReport",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: "notLatched",
      updatedAtMs: "1766900000100",
    },
    {
      id: 5,
      deviceID: "d4e5f607-4444-4555-8666-777788889999",
      name: "Mac-Air-DS",
      isHost: false,
      isLocal: false,
      isSimulated: true,
      platform: "macOS",
      osFamily: "macOS",
      osVersion: "15.4",
      osDistribution: null,
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "freshHeartbeat",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "interrupted",
      robotMedium: "ethernet",
      robotEvidence: "hostReport",
      robotStale: false,
      robotLabel: "1323",
      emergencyState: "notLatched",
      emergencyEvidence: "hostReport",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: "notLatched",
      updatedAtMs: "1766900000100",
    },
    {
      id: 6,
      deviceID: null,
      name: "Spare-Linux",
      isHost: false,
      isLocal: false,
      isSimulated: true,
      platform: "linuxOther",
      osFamily: "linux",
      osVersion: null,
      osDistribution: null,
      station: null,
      isReady: false,
      roomConnected: true,
      presenceState: "online",
      presenceEvidence: "freshHeartbeat",
      presenceStale: false,
      remoteEvidenceStale: false,
      robotState: "unknown",
      robotMedium: "unknown",
      robotEvidence: "unavailable",
      robotStale: false,
      robotLabel: "2910",
      emergencyState: "unknown",
      emergencyEvidence: "unavailable",
      emergencyStale: false,
      emergencyOriginMemberId: null,
      emergencyIncidentSequence: null,
      emergencyLastKnownState: null,
      updatedAtMs: "1766900000100",
    },
  ];
}

function makeBaseSixPeerLinks(): TopologyPeerLink[] {
  return [
    {
      id: "1-2",
      fromId: 1,
      toId: 2,
      transports: [
        { kind: "ethernet", status: "connected" },
        { kind: "wifi", status: "connected" },
        { kind: "bluetooth", status: "connected" },
      ],
    },
    {
      id: "1-3",
      fromId: 1,
      toId: 3,
      transports: [
        { kind: "wifi", status: "connected" },
        { kind: "bluetooth", status: "connected" },
      ],
    },
    {
      id: "1-4",
      fromId: 1,
      toId: 4,
      transports: [
        { kind: "ethernet", status: "connected" },
        { kind: "wifi", status: "connected" },
      ],
    },
    {
      id: "1-5",
      fromId: 1,
      toId: 5,
      transports: [{ kind: "bluetooth", status: "connected" }],
    },
    {
      id: "1-6",
      fromId: 1,
      toId: 6,
      transports: [
        { kind: "ethernet", status: "interrupted" },
        { kind: "wifi", status: "connected" },
        { kind: "bluetooth", status: "connected" },
      ],
    },
  ];
}

export function createTopologyPreviewScenario(scenario: TopologyPreviewScenarioId): RoomTopologyModel {
  const members = makeBaseSixMembers();
  const peerLinks = makeBaseSixPeerLinks();
  const baseMeta = {
    isSimulatedPreview: true,
    protocolVersion: "msrm-v2" as const,
    roomID: "81985529216486895",
    roomCode: "004218",
    revision: "42",
    dataSource: "simulatedPreview" as const,
    updatedAtMs: "1766900000100",
    isStale: false,
  };

  switch (scenario) {
    case "oneHostUnassigned":
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members: [
          {
            ...members[0],
            isReady: false,
            station: null,
            robotState: "disconnected",
            robotMedium: "none",
          },
        ],
        peerLinks: [],
      };

    case "sixAllUnassigned":
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members,
        peerLinks,
      };

    case "sixPartiallyAssigned": {
      members[0].station = 0; // Red 1
      members[0].isReady = true;
      members[1].station = 3; // Blue 1
      members[1].isReady = true;
      members[2].station = 1; // Red 2
      members[3].station = 4; // Blue 2
      // members[4] & members[5] remain unassigned on the dashed circle
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members,
        peerLinks,
      };
    }

    case "sixFullyAssigned": {
      members[0].station = 0; // Red 1
      members[0].isReady = true;
      members[2].station = 1; // Red 2
      members[4].station = 2; // Red 3
      members[1].station = 3; // Blue 1
      members[1].isReady = true;
      members[3].station = 4; // Blue 2
      members[3].isReady = true;
      members[5].station = 5; // Blue 3
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members,
        peerLinks,
      };
    }

    case "linkDropAndRobotFaults": {
      members[0].station = 0; // Red 1, robot connected (eth)
      members[0].isReady = true;
      members[1].station = 3; // Blue 1, robot connected (wifi)
      members[1].isReady = true;
      members[2].station = 1; // Red 2, robot connecting (wifi)
      members[3].station = 4; // Blue 2, robot disconnected (none) while room online!
      members[4].station = 2; // Red 3, robot interrupted (eth)
      members[5].station = null; // Unassigned, robot unknown, room offline
      members[5].roomConnected = false;
      members[5].presenceState = "offline";
      members[5].presenceEvidence = "hostReport";
      members[5].isReady = false;
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members,
        peerLinks: [
          {
            id: "1-2",
            fromId: 1,
            toId: 2,
            transports: [
              { kind: "ethernet", status: "interrupted" },
              { kind: "wifi", status: "connected" },
              { kind: "bluetooth", status: "connected" },
            ],
          },
          {
            id: "1-3",
            fromId: 1,
            toId: 3,
            transports: [
              { kind: "ethernet", status: "connected" },
              { kind: "wifi", status: "degraded" },
            ],
          },
          {
            id: "1-4",
            fromId: 1,
            toId: 4,
            transports: [{ kind: "bluetooth", status: "connected" }],
          },
          {
            id: "1-5",
            fromId: 1,
            toId: 5,
            transports: [
              { kind: "ethernet", status: "connected" },
              { kind: "wifi", status: "connected" },
              { kind: "bluetooth", status: "connected" },
            ],
          },
          {
            id: "1-6",
            fromId: 1,
            toId: 6,
            transports: [
              { kind: "wifi", status: "interrupted" },
              { kind: "bluetooth", status: "interrupted" },
            ],
          },
        ],
      };
    }

    case "v2EmergencyAndStale": {
      members[0].station = 0; // Local host latched
      members[0].isReady = false;
      members[0].emergencyState = "latched";
      members[0].emergencyEvidence = "localDirect";
      members[0].emergencyOriginMemberId = 1;
      members[0].emergencyIncidentSequence = "1";
      members[0].emergencyLastKnownState = "latched";

      members[1].station = 3; // Remote latched report received
      members[1].isReady = false;
      members[1].emergencyState = "latched";
      members[1].emergencyEvidence = "hostReport";
      members[1].emergencyOriginMemberId = 1;
      members[1].emergencyIncidentSequence = "1";
      members[1].emergencyLastKnownState = "latched";

      members[2].station = 1; // Last known latched, now stale/expired
      members[2].isReady = false;
      members[2].roomConnected = false;
      members[2].presenceState = "unknown";
      members[2].presenceEvidence = "staleReport";
      members[2].presenceStale = true;
      members[2].remoteEvidenceStale = true;
      members[2].robotState = "unknown";
      members[2].robotMedium = "unknown";
      members[2].robotEvidence = "staleReport";
      members[2].robotStale = true;
      members[2].emergencyState = "unknown";
      members[2].emergencyEvidence = "staleReport";
      members[2].emergencyStale = true;
      members[2].emergencyOriginMemberId = 1;
      members[2].emergencyIncidentSequence = "1";
      members[2].emergencyLastKnownState = "latched";

      members[3].station = null; // Peer status unknown (no report received)
      members[3].isReady = false;
      members[3].emergencyState = "unknown";
      members[3].emergencyEvidence = "unavailable";
      members[3].emergencyLastKnownState = null;

      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 1,
        viewerIsHost: true,
        canAssignStations: true,
        canUnassignStations: true,
        canKickMembers: true,
        members: members.slice(0, 4),
        peerLinks: [
          {
            id: "1-2",
            fromId: 1,
            toId: 2,
            transports: [
              { kind: "ethernet", status: "connected" },
              { kind: "wifi", status: "connected" },
            ],
          },
          {
            id: "1-3",
            fromId: 1,
            toId: 3,
            transports: [
              { kind: "wifi", status: "interrupted" },
              { kind: "bluetooth", status: "interrupted" },
            ],
            stale: true,
          },
          {
            id: "1-4",
            fromId: 1,
            toId: 4,
            transports: [{ kind: "bluetooth", status: "connected" }],
          },
        ],
      };
    }

    case "memberPerspective": {
      members[0].isLocal = false;
      members[0].presenceEvidence = "freshHeartbeat";
      members[0].robotEvidence = "hostReport";
      members[0].emergencyEvidence = "hostReport";
      members[1].isLocal = true;
      members[1].presenceEvidence = "localDirect";
      members[1].robotEvidence = "localDirect";
      members[1].emergencyEvidence = "localDirect";
      members[0].station = null; // Host unassigned
      members[1].station = 3; // Local member on Blue 1
      members[1].isReady = true;
      members[2].station = 0; // Red 1
      members[3].station = null; // Unassigned
      members[4].station = 4; // Blue 2
      members[5].station = null; // Unassigned
      return {
        ...baseMeta,
        stageKind: "lobby",
        localMemberId: 2,
        viewerIsHost: false,
        canAssignStations: false,
        canUnassignStations: false,
        canKickMembers: false,
        members,
        peerLinks,
      };
    }
  }
}

/** Pure immutable helpers for interactive isolated preview mode. */
export function previewAssignStation(
  model: RoomTopologyModel,
  memberId: number,
  station: number | null,
): RoomTopologyModel {
  if (!model.isSimulatedPreview || !model.canAssignStations) return model;
  if (station !== null) {
    if (station < 0 || station > 5) return model;
    const occupied = model.members.some((m) => m.id !== memberId && m.station === station);
    if (occupied) return model;
  } else if (!model.canUnassignStations) {
    return model;
  }
  return {
    ...model,
    members: model.members.map((m) => {
      if (m.id !== memberId) return m;
      const changed = m.station !== station;
      // ADR-0031: station change synchronously clears Ready.
      return { ...m, station, isReady: changed ? false : m.isReady };
    }),
  };
}

export function previewKickMember(model: RoomTopologyModel, memberId: number): RoomTopologyModel {
  if (!model.isSimulatedPreview || !model.canKickMembers) return model;
  const target = model.members.find((m) => m.id === memberId);
  if (!target || target.isHost) return model;
  return {
    ...model,
    members: model.members.filter((m) => m.id !== memberId),
    peerLinks: model.peerLinks.filter((l) => l.fromId !== memberId && l.toId !== memberId),
  };
}

export function previewSetMemberCount(model: RoomTopologyModel, count: number): RoomTopologyModel {
  if (!model.isSimulatedPreview) return model;
  const targetCount = clamp(Math.round(count), 1, 6);
  const templateMembers = makeBaseSixMembers();
  const templateLinks = makeBaseSixPeerLinks();
  const existingById = new Map(model.members.map((m) => [m.id, m]));
  const nextMembers: TopologyComputerNode[] = [];
  for (let i = 0; i < targetCount; i += 1) {
    const tmpl = templateMembers[i];
    const existing = existingById.get(tmpl.id);
    if (existing) {
      nextMembers.push(existing);
    } else {
      nextMembers.push({
        ...tmpl,
        isLocal: model.localMemberId === tmpl.id,
        station: null,
      });
    }
  }
  const activeIds = new Set(nextMembers.map((m) => m.id));
  const existingLinkById = new Map(model.peerLinks.map((l) => [l.id, l]));
  const nextLinks = templateLinks
    .filter((l) => activeIds.has(l.fromId) && activeIds.has(l.toId))
    .map((l) => existingLinkById.get(l.id) ?? l);
  return {
    ...model,
    members: nextMembers,
    peerLinks: nextLinks,
  };
}

export function previewCycleRobotState(model: RoomTopologyModel, memberId: number): RoomTopologyModel {
  if (!model.isSimulatedPreview) return model;
  const order: { state: RobotConnectionState; medium: RobotLinkMedium }[] = [
    { state: "connected", medium: "ethernet" },
    { state: "connected", medium: "wifi" },
    { state: "connecting", medium: "wifi" },
    { state: "interrupted", medium: "ethernet" },
    { state: "disconnected", medium: "none" },
    { state: "unknown", medium: "unknown" },
  ];
  return {
    ...model,
    members: model.members.map((m) => {
      if (m.id !== memberId) return m;
      const idx = order.findIndex((o) => o.state === m.robotState && o.medium === m.robotMedium);
      const next = order[(idx + 1) % order.length];
      return { ...m, robotState: next.state, robotMedium: next.medium };
    }),
  };
}

export function previewTogglePeerTransport(
  model: RoomTopologyModel,
  linkId: string,
  kind: PeerTransportKind,
): RoomTopologyModel {
  if (!model.isSimulatedPreview) return model;
  return {
    ...model,
    peerLinks: model.peerLinks.map((link) => {
      if (link.id !== linkId) return link;
      const existing = link.transports.find((tr) => tr.kind === kind);
      let nextTransports: PeerTransport[];
      if (!existing) {
        nextTransports = [...link.transports, { kind, status: "connected" }];
      } else if (existing.status === "connected") {
        nextTransports = link.transports.map((tr) => (tr.kind === kind ? { ...tr, status: "interrupted" } : tr));
      } else {
        nextTransports = link.transports.filter((tr) => tr.kind !== kind);
        if (nextTransports.length === 0) {
          nextTransports = [{ kind, status: "interrupted" }];
        }
      }
      const order: PeerTransportKind[] = ["ethernet", "wifi", "bluetooth", "lan"];
      nextTransports.sort((a, b) => order.indexOf(a.kind) - order.indexOf(b.kind));
      return { ...link, transports: nextTransports };
    }),
  };
}
