// Typed, fail-closed Tauri IPC client for gated MSRM v2 room commands (`room_v2_*`).
//
// Safety & scope boundary:
// - Mirrors the exact 15 `v2_*` operations in `Sources/DSCoreFFI/MatchRoomBridge.swift`
//   and `app/src-tauri/src/room.rs`.
// - Production `DSCoreFFI` defaults to `v2Gate == .disabled` (fail-closed), returning
//   structured `{ ok: false, code: "v2GateDisabled" }`. This client never attempts to
//   bypass the gate, never invokes single-robot `core_*` commands, and has zero import-time
//   side effects (no DOM access, no global translation mutations, no v1 UI changes).
import { invoke } from "@tauri-apps/api/core";
import {
  isValidDisplayName,
  isValidIPv4Literal,
  isValidRoomCode,
  isValidUInt32Number,
  isValidUInt64Decimal,
  type RoomReply,
  type RoomStatus,
} from "./room";

export const ROOM_V2_GATE_DISABLED_CODE = "v2GateDisabled" as const;

export const ROOM_V2_COMMANDS = {
  hostCreate: "room_v2_host_create",
  memberJoin: "room_v2_member_join",
  memberAddPath: "room_v2_member_add_path",
  memberDropPath: "room_v2_member_drop_path",
  assignStation: "room_v2_assign_station",
  setReady: "room_v2_set_ready",
  startMatch: "room_v2_start_match",
  abortMatch: "room_v2_abort_match",
  returnToLobby: "room_v2_return_to_lobby",
  triggerSpaceEstop: "room_v2_trigger_space_estop",
  triggerReturnDisable: "room_v2_trigger_return_disable",
  resetLocalEstop: "room_v2_reset_local_estop",
  poll: "room_v2_poll",
  exportP7Bundle: "room_v2_export_p7_bundle",
  stop: "room_v2_stop",
} as const;

export type RoomV2CommandName = (typeof ROOM_V2_COMMANDS)[keyof typeof ROOM_V2_COMMANDS];

export const ROOM_V2_ALL_COMMANDS: readonly RoomV2CommandName[] = [
  ROOM_V2_COMMANDS.hostCreate,
  ROOM_V2_COMMANDS.memberJoin,
  ROOM_V2_COMMANDS.memberAddPath,
  ROOM_V2_COMMANDS.memberDropPath,
  ROOM_V2_COMMANDS.assignStation,
  ROOM_V2_COMMANDS.setReady,
  ROOM_V2_COMMANDS.startMatch,
  ROOM_V2_COMMANDS.abortMatch,
  ROOM_V2_COMMANDS.returnToLobby,
  ROOM_V2_COMMANDS.triggerSpaceEstop,
  ROOM_V2_COMMANDS.triggerReturnDisable,
  ROOM_V2_COMMANDS.resetLocalEstop,
  ROOM_V2_COMMANDS.poll,
  ROOM_V2_COMMANDS.exportP7Bundle,
  ROOM_V2_COMMANDS.stop,
] as const;

export type RoomV2ErrorCode =
  | "v2GateDisabled"
  | "v1Active"
  | "v2Active"
  | "v2NotActive"
  | "v2WrongRole"
  | "v2InvalidPathKind"
  | "v2PathNotFound"
  | "v2OperationRejected"
  | "v2P7NotAttached"
  | "v2P7ExportFailed"
  | "unknownOperation"
  | "invalidArgument"
  | "invalidRoomCode"
  | "invalidName"
  | "invalidAddress"
  | "invalidPhase"
  | "invalidStation"
  | "invalidMember"
  | "unknownInterface"
  | "interfaceUnsupported"
  | "bindFailed"
  | "socketFailed"
  | "coreUnavailable"
  | "bridgeError";

export type RoomV2TcpPathKind = "ethernet" | "wifi";
export type RoomV2DropPathKind = "ethernet" | "wifi" | "bluetooth";
export type RoomV2StartPhase = "auto" | "countdown";
export type RoomV2KeyScope = "global" | "foreground";

export interface RoomV2HostCreateParams {
  displayName: string;
  roomCode?: string;
  interface?: string | null;
  port?: number;
  loopback?: boolean;
  startTransport?: boolean;
}

export interface RoomV2MemberJoinParams {
  roomCode: string;
  displayName: string;
  hostAddress?: string | null;
  port?: number;
  pathKind?: RoomV2TcpPathKind;
  interface?: string | null;
  loopback?: boolean;
}

export interface RoomV2MemberAddPathParams {
  pathKind: RoomV2TcpPathKind;
  hostAddress?: string | null;
  port?: number;
  interface?: string | null;
  loopback?: boolean;
}

export interface RoomV2MemberDropPathParams {
  pathKind?: RoomV2DropPathKind;
  /** Canonical decimal UInt64 string (1..18446744073709551615) to avoid JS 53-bit truncation. */
  instanceId?: string;
  all?: boolean;
}

export interface RoomV2AssignStationParams {
  memberId: number;
  /** 0..5 for Red 1..3 / Blue 1..3, or `null` to unassign in MSRM v2. */
  station: number | null;
}

export interface RoomV2SetReadyParams {
  ready: boolean;
}

export interface RoomV2StartMatchParams {
  matchId?: number;
  phase?: RoomV2StartPhase;
}

export interface RoomV2KeyScopeParams {
  scope?: RoomV2KeyScope;
}

export interface RoomV2PollParams {
  force?: boolean;
  now?: number;
}

export interface RoomV2ExportP7BundleParams {
  directory: string;
  overwrite?: boolean;
  writtenAt?: string;
}

export interface RoomV2StopSemanticsFlags {
  lastStopSemantic?: string | null;
  lastStopDetail?: string | null;
  localDisableActive: boolean;
  hostAbortedMatchActive: boolean;
  roomGlobalEmergencyLatched: boolean;
  roomLinkLossActive: boolean;
  localSafetyGateLossActive: boolean;
  robotReportedEmergencyActive: boolean;
}

export interface RoomV2PeerEmergencyView {
  memberID: number;
  state: string;
  evidence: string;
  originMemberID?: number | null;
  incidentSequence?: string | null;
}

export interface RoomV2SafetySnapshot {
  schemaVersion: number;
  sessionStage: string;
  roomID?: string | null;
  localMemberID?: number | null;
  roomEmergencyArmed: boolean;
  localEmergencyState: string;
  localEmergencyEvidence: string;
  activeLatchOriginMemberID?: number | null;
  activeLatchIncidentSequence?: string | null;
  activeLatchRoomID?: string | null;
  deliveryStatus: string;
  localMatchState: string;
  localMatchID?: number | null;
  assignedStation?: number | null;
  readyConsent: boolean;
  canEnableLocalRobot: boolean;
  canSetReady: boolean;
  seenIncidentCount: number;
  pendingReplayCount: number;
  localLatchTransitionCount: number;
  localSafetyActuationCount: number;
  manualResetCount: number;
  stopSemantics: RoomV2StopSemanticsFlags;
  peerEmergencies: RoomV2PeerEmergencyView[];
}

export interface RoomP7ExportSummary {
  directory: string;
  lineCount: number;
  truncated: boolean;
  clockAnomalies: number;
  droppedEventCount: number;
  deviceSHA256: string;
  eventsSHA256: string;
  writtenAt: string;
}

export interface RoomV2Reply extends RoomReply {
  room?: RoomStatus;
  roomID?: string | null;
  pathKind?: RoomV2DropPathKind | string | null;
  pathInstanceID?: string | null;
  v2Safety?: RoomV2SafetySnapshot | null;
  p7Export?: RoomP7ExportSummary | null;
}

export type RoomV2ErrorCategory =
  | "none"
  | "gateDisabled"
  | "v1Conflict"
  | "sessionState"
  | "validation"
  | "p7Export"
  | "transport"
  | "bridge";

export interface RoomV2ErrorClassification {
  category: RoomV2ErrorCategory;
  code: string | null;
  gateDisabled: boolean;
  retryable: boolean;
}

export type RoomV2P7ExportOutcome =
  | {
      ok: true;
      summary: RoomP7ExportSummary;
      reply: RoomV2Reply;
    }
  | {
      ok: false;
      gateDisabled: boolean;
      code: string;
      detail?: string;
      reply: RoomV2Reply;
    };

export type RoomV2InvokeFn = <T = unknown>(command: string, args?: Record<string, unknown>) => Promise<T>;

const SHA256_HEX_RE = /^[0-9a-f]{64}$/i;

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function isNonNegativeInt(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0;
}

function isValidPort(value: unknown, allowZero: boolean): value is number {
  const min = allowZero ? 0 : 1;
  return typeof value === "number" && Number.isInteger(value) && value >= min && value <= 65535;
}

function isTcpPathKind(value: unknown): value is RoomV2TcpPathKind {
  return value === "ethernet" || value === "wifi";
}

function isDropPathKind(value: unknown): value is RoomV2DropPathKind {
  return value === "ethernet" || value === "wifi" || value === "bluetooth";
}

function isStartPhase(value: unknown): value is RoomV2StartPhase {
  return value === "auto" || value === "countdown";
}

function isKeyScope(value: unknown): value is RoomV2KeyScope {
  return value === "global" || value === "foreground";
}

function isPositiveUInt64Decimal(value: unknown): value is string {
  return isValidUInt64Decimal(value) && value !== "0";
}

function isValidMemberId(value: unknown): value is number {
  return isValidUInt32Number(value) && value >= 1;
}

function isValidOptionalStation(value: unknown): value is number | null {
  if (value === null) return true;
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= 5;
}

function validationFailure(code: RoomV2ErrorCode, detail: string): RoomV2Reply {
  return { ok: false, code, detail };
}

function normalizeOptionalInterface(
  raw: unknown,
): { ok: true; value?: string } | { ok: false; reply: RoomV2Reply } {
  if (raw === undefined || raw === null) return { ok: true };
  if (typeof raw !== "string") {
    return { ok: false, reply: validationFailure("invalidArgument", "interface must be a string") };
  }
  if (raw.includes("\0")) {
    return { ok: false, reply: validationFailure("invalidArgument", "interface must not contain NUL") };
  }
  const trimmed = raw.trim();
  return trimmed.length > 0 ? { ok: true, value: trimmed } : { ok: true };
}

function normalizeOptionalHostAddress(
  raw: unknown,
): { ok: true; value?: string } | { ok: false; reply: RoomV2Reply } {
  if (raw === undefined || raw === null) return { ok: true };
  if (typeof raw !== "string") {
    return { ok: false, reply: validationFailure("invalidAddress", "hostAddress must be a string") };
  }
  if (raw.length === 0) return { ok: true };
  if (!isValidIPv4Literal(raw)) {
    return { ok: false, reply: validationFailure("invalidAddress", "hostAddress must be a dotted IPv4 literal") };
  }
  return { ok: true, value: raw };
}

export function isValidP7ExportSummary(raw: unknown): raw is RoomP7ExportSummary {
  if (!isPlainRecord(raw)) return false;
  return (
    typeof raw.directory === "string" &&
    raw.directory.length > 0 &&
    isNonNegativeInt(raw.lineCount) &&
    typeof raw.truncated === "boolean" &&
    isNonNegativeInt(raw.clockAnomalies) &&
    isNonNegativeInt(raw.droppedEventCount) &&
    typeof raw.deviceSHA256 === "string" &&
    SHA256_HEX_RE.test(raw.deviceSHA256) &&
    typeof raw.eventsSHA256 === "string" &&
    SHA256_HEX_RE.test(raw.eventsSHA256) &&
    typeof raw.writtenAt === "string" &&
    raw.writtenAt.length > 0
  );
}

export function isValidV2SafetySnapshot(raw: unknown): raw is RoomV2SafetySnapshot {
  if (!isPlainRecord(raw)) return false;
  if (!isNonNegativeInt(raw.schemaVersion)) return false;
  if (typeof raw.sessionStage !== "string") return false;
  if (raw.roomID !== undefined && raw.roomID !== null && !isValidUInt64Decimal(raw.roomID)) return false;
  if (raw.localMemberID !== undefined && raw.localMemberID !== null && !isValidMemberId(raw.localMemberID)) return false;
  if (typeof raw.roomEmergencyArmed !== "boolean") return false;
  if (typeof raw.localEmergencyState !== "string" || typeof raw.localEmergencyEvidence !== "string") return false;
  if (
    raw.activeLatchOriginMemberID !== undefined &&
    raw.activeLatchOriginMemberID !== null &&
    !isValidMemberId(raw.activeLatchOriginMemberID)
  ) {
    return false;
  }
  if (
    raw.activeLatchIncidentSequence !== undefined &&
    raw.activeLatchIncidentSequence !== null &&
    !isValidUInt64Decimal(raw.activeLatchIncidentSequence)
  ) {
    return false;
  }
  if (
    raw.activeLatchRoomID !== undefined &&
    raw.activeLatchRoomID !== null &&
    !isValidUInt64Decimal(raw.activeLatchRoomID)
  ) {
    return false;
  }
  if (typeof raw.deliveryStatus !== "string" || typeof raw.localMatchState !== "string") return false;
  if (raw.localMatchID !== undefined && raw.localMatchID !== null && !isValidUInt32Number(raw.localMatchID)) return false;
  if (raw.assignedStation !== undefined && raw.assignedStation !== null && !isValidOptionalStation(raw.assignedStation)) {
    return false;
  }
  if (
    typeof raw.readyConsent !== "boolean" ||
    typeof raw.canEnableLocalRobot !== "boolean" ||
    typeof raw.canSetReady !== "boolean"
  ) {
    return false;
  }
  if (
    !isNonNegativeInt(raw.seenIncidentCount) ||
    !isNonNegativeInt(raw.pendingReplayCount) ||
    !isNonNegativeInt(raw.localLatchTransitionCount) ||
    !isNonNegativeInt(raw.localSafetyActuationCount) ||
    !isNonNegativeInt(raw.manualResetCount)
  ) {
    return false;
  }
  if (!isPlainRecord(raw.stopSemantics)) return false;
  const flags = raw.stopSemantics;
  if (
    typeof flags.localDisableActive !== "boolean" ||
    typeof flags.hostAbortedMatchActive !== "boolean" ||
    typeof flags.roomGlobalEmergencyLatched !== "boolean" ||
    typeof flags.roomLinkLossActive !== "boolean" ||
    typeof flags.localSafetyGateLossActive !== "boolean" ||
    typeof flags.robotReportedEmergencyActive !== "boolean"
  ) {
    return false;
  }
  if (!Array.isArray(raw.peerEmergencies)) return false;
  for (const peer of raw.peerEmergencies) {
    if (!isPlainRecord(peer)) return false;
    if (!isValidMemberId(peer.memberID)) return false;
    if (typeof peer.state !== "string" || typeof peer.evidence !== "string") return false;
    if (peer.originMemberID !== undefined && peer.originMemberID !== null && !isValidMemberId(peer.originMemberID)) {
      return false;
    }
    if (
      peer.incidentSequence !== undefined &&
      peer.incidentSequence !== null &&
      !isValidUInt64Decimal(peer.incidentSequence)
    ) {
      return false;
    }
  }
  return true;
}

/** Validates raw IPC replies fail-closed without mutating the input object. */
export function parseRoomV2Reply(raw: unknown, options?: { requireP7Export?: boolean }): RoomV2Reply {
  if (!isPlainRecord(raw) || typeof raw.ok !== "boolean") {
    return { ok: false, code: "bridgeError", detail: "malformed v2 room reply" };
  }
  if (!raw.ok) {
    const code = typeof raw.code === "string" && raw.code.length > 0 ? raw.code : "bridgeError";
    const out: RoomV2Reply = { ok: false, code };
    if (typeof raw.detail === "string") out.detail = raw.detail;
    if (isPlainRecord(raw.room)) out.room = raw.room as unknown as RoomStatus;
    if (isValidV2SafetySnapshot(raw.v2Safety)) out.v2Safety = raw.v2Safety;
    return out;
  }
  if (raw.roomID !== undefined && raw.roomID !== null && !isValidUInt64Decimal(raw.roomID)) {
    return { ok: false, code: "bridgeError", detail: "invalid roomID in v2 room reply" };
  }
  if (raw.pathInstanceID !== undefined && raw.pathInstanceID !== null && !isValidUInt64Decimal(raw.pathInstanceID)) {
    return { ok: false, code: "bridgeError", detail: "invalid pathInstanceID in v2 room reply" };
  }
  if (raw.v2Safety !== undefined && raw.v2Safety !== null && !isValidV2SafetySnapshot(raw.v2Safety)) {
    return { ok: false, code: "bridgeError", detail: "invalid v2Safety snapshot in v2 room reply" };
  }
  if (raw.p7Export !== undefined && raw.p7Export !== null && !isValidP7ExportSummary(raw.p7Export)) {
    return { ok: false, code: "bridgeError", detail: "invalid p7Export summary in v2 room reply" };
  }
  if (options?.requireP7Export && !isValidP7ExportSummary(raw.p7Export)) {
    return { ok: false, code: "bridgeError", detail: "missing p7Export summary in successful export reply" };
  }
  return raw as unknown as RoomV2Reply;
}

export function isV2GateDisabledReply(reply: Pick<RoomV2Reply, "ok" | "code"> | null | undefined): boolean {
  return Boolean(reply && reply.ok === false && reply.code === ROOM_V2_GATE_DISABLED_CODE);
}

export function classifyRoomV2Error(reply: Pick<RoomV2Reply, "ok" | "code"> | null | undefined): RoomV2ErrorClassification {
  if (!reply || reply.ok) {
    return { category: "none", code: null, gateDisabled: false, retryable: false };
  }
  const code = typeof reply.code === "string" && reply.code.length > 0 ? reply.code : "bridgeError";
  switch (code) {
    case ROOM_V2_GATE_DISABLED_CODE:
      return { category: "gateDisabled", code, gateDisabled: true, retryable: false };
    case "v1Active":
      return { category: "v1Conflict", code, gateDisabled: false, retryable: false };
    case "v2Active":
    case "v2NotActive":
    case "v2WrongRole":
    case "v2PathNotFound":
    case "v2OperationRejected":
      return { category: "sessionState", code, gateDisabled: false, retryable: false };
    case "v2P7NotAttached":
    case "v2P7ExportFailed":
      return { category: "p7Export", code, gateDisabled: false, retryable: code === "v2P7ExportFailed" };
    case "v2InvalidPathKind":
    case "invalidArgument":
    case "invalidRoomCode":
    case "invalidName":
    case "invalidAddress":
    case "invalidPhase":
    case "invalidStation":
    case "invalidMember":
    case "unknownInterface":
    case "interfaceUnsupported":
      return { category: "validation", code, gateDisabled: false, retryable: false };
    case "bindFailed":
    case "socketFailed":
      return { category: "transport", code, gateDisabled: false, retryable: true };
    default:
      return { category: "bridge", code, gateDisabled: false, retryable: false };
  }
}

/** Pure bilingual operator message lookup for v2 room error codes (never leaks raw `detail`). */
export function roomV2ErrorMessage(code: string | null | undefined, lang: "zh" | "en" = "zh"): string {
  if (!code) return "";
  const zh = lang === "zh";
  switch (code) {
    case ROOM_V2_GATE_DISABLED_CODE:
      return zh
        ? "MSRM v2 联机运行时门控当前已关闭（默认安全阻断）。"
        : "MSRM v2 runtime gate is disabled (fail-closed by default).";
    case "v1Active":
      return zh
        ? "当前存在活跃的 v1 联机房间，请先退出或关闭后再使用 v2 命令。"
        : "An MSRM v1 room session is active; leave or close it before using v2 commands.";
    case "v2Active":
      return zh
        ? "当前已存在活跃的 MSRM v2 会话，请先停止当前会话。"
        : "An MSRM v2 session is already active; stop it first.";
    case "v2NotActive":
      return zh
        ? "当前没有活跃的 MSRM v2 会话。"
        : "No active MSRM v2 session.";
    case "v2WrongRole":
      return zh
        ? "当前角色无权执行该 MSRM v2 操作。"
        : "Current v2 room role cannot perform this operation.";
    case "v2InvalidPathKind":
      return zh
        ? "链路介质类型无效（TCP 仅支持 ethernet/wifi；拆除支持 ethernet/wifi/bluetooth）。"
        : "Invalid v2 path kind (TCP supports ethernet/wifi; drop supports ethernet/wifi/bluetooth).";
    case "v2PathNotFound":
      return zh
        ? "未找到指定的成员链路实例。"
        : "Specified member path instance was not found.";
    case "v2OperationRejected":
      return zh
        ? "该 MSRM v2 操作被当前房间状态或本机安全门拒绝。"
        : "The MSRM v2 operation was rejected by room state or the local safety gate.";
    case "v2P7NotAttached":
      return zh
        ? "当前运行时未挂载 P7 证据采集器，无法导出证据包。"
        : "No P7 evidence exporter is attached to the current runtime.";
    case "v2P7ExportFailed":
      return zh
        ? "P7 证据包导出失败，请检查目标目录权限与路径是否已存在。"
        : "Failed to export P7 evidence bundle; check target directory permissions and overwrite policy.";
    case "invalidRoomCode":
      return zh
        ? "房间码必须是 6 位数字（保留前导零）。"
        : "Room code must be 6 ASCII digits (preserving leading zeros).";
    case "invalidName":
      return zh
        ? "显示名无效（非空、首尾无空格、不含控制字符且不超过 32 字节）。"
        : "Display name is invalid (non-empty, <= 32 UTF-8 bytes, no leading/trailing spaces or control chars).";
    case "invalidAddress":
      return zh
        ? "房主地址必须是点分 IPv4 字面量。"
        : "Host address must be a dotted IPv4 literal.";
    case "invalidPhase":
      return zh
        ? "开赛阶段参数无效（仅支持 auto 或 countdown）。"
        : "Invalid v2 start phase (expected auto or countdown).";
    case "invalidStation":
      return zh
        ? "站位参数无效（0–5 或 null 表示未分配）。"
        : "Invalid station (expected 0..5 or null to unassign).";
    case "invalidMember":
      return zh
        ? "成员编号必须是正整数。"
        : "Member ID must be a positive integer.";
    case "invalidArgument":
      return zh
        ? "MSRM v2 命令参数无效。"
        : "Invalid MSRM v2 command argument.";
    case "coreUnavailable":
      return zh
        ? "底层控制核心不可用。"
        : "Core control bridge is unavailable.";
    case "bridgeError":
      return zh
        ? "MSRM v2 桥接返回异常。"
        : "Unexpected MSRM v2 bridge response.";
    default:
      return zh ? `MSRM v2 请求被拒绝（${code}）。` : `MSRM v2 request rejected (${code}).`;
  }
}

async function invokeRoomV2(
  invoker: RoomV2InvokeFn,
  command: RoomV2CommandName,
  args?: Record<string, unknown>,
  options?: { requireP7Export?: boolean },
): Promise<RoomV2Reply> {
  try {
    const raw = args && Object.keys(args).length > 0
      ? await invoker<unknown>(command, args)
      : await invoker<unknown>(command);
    return parseRoomV2Reply(raw, options);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    return { ok: false, code: "bridgeError", detail };
  }
}

export interface RoomV2Client {
  hostCreate(params: RoomV2HostCreateParams): Promise<RoomV2Reply>;
  memberJoin(params: RoomV2MemberJoinParams): Promise<RoomV2Reply>;
  memberAddPath(params: RoomV2MemberAddPathParams): Promise<RoomV2Reply>;
  memberDropPath(params: RoomV2MemberDropPathParams): Promise<RoomV2Reply>;
  assignStation(params: RoomV2AssignStationParams): Promise<RoomV2Reply>;
  setReady(params: RoomV2SetReadyParams): Promise<RoomV2Reply>;
  startMatch(params?: RoomV2StartMatchParams): Promise<RoomV2Reply>;
  abortMatch(): Promise<RoomV2Reply>;
  returnToLobby(): Promise<RoomV2Reply>;
  triggerSpaceEstop(params?: RoomV2KeyScopeParams): Promise<RoomV2Reply>;
  triggerReturnDisable(params?: RoomV2KeyScopeParams): Promise<RoomV2Reply>;
  resetLocalEstop(): Promise<RoomV2Reply>;
  poll(params?: RoomV2PollParams): Promise<RoomV2Reply>;
  exportP7Bundle(params: RoomV2ExportP7BundleParams): Promise<RoomV2P7ExportOutcome>;
  stop(): Promise<RoomV2Reply>;
}

/**
 * Creates a typed, fail-closed client for all 15 gated `room_v2_*` Tauri IPC commands.
 * Defaults to Tauri's `@tauri-apps/api/core::invoke`.
 */
export function createRoomV2Client(invoker: RoomV2InvokeFn = invoke): RoomV2Client {
  return {
    async hostCreate(params: RoomV2HostCreateParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params) || typeof params.displayName !== "string" || !isValidDisplayName(params.displayName)) {
        return validationFailure("invalidName", "displayName failed validation");
      }
      const args: Record<string, unknown> = { displayName: params.displayName };
      if (params.roomCode !== undefined) {
        if (typeof params.roomCode !== "string" || !isValidRoomCode(params.roomCode)) {
          return validationFailure("invalidRoomCode", "roomCode must be 6 ASCII digits");
        }
        args.roomCode = params.roomCode;
      }
      const iface = normalizeOptionalInterface(params.interface);
      if (!iface.ok) return iface.reply;
      if (iface.value !== undefined) args.interface = iface.value;
      if (params.port !== undefined) {
        if (!isValidPort(params.port, true)) {
          return validationFailure("invalidArgument", "port must be an integer in 0..65535");
        }
        args.port = params.port;
      }
      if (params.loopback !== undefined) {
        if (typeof params.loopback !== "boolean") {
          return validationFailure("invalidArgument", "loopback must be a boolean");
        }
        args.loopback = params.loopback;
      }
      if (params.startTransport !== undefined) {
        if (typeof params.startTransport !== "boolean") {
          return validationFailure("invalidArgument", "startTransport must be a boolean");
        }
        args.startTransport = params.startTransport;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.hostCreate, args);
    },

    async memberJoin(params: RoomV2MemberJoinParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params) || typeof params.roomCode !== "string" || !isValidRoomCode(params.roomCode)) {
        return validationFailure("invalidRoomCode", "roomCode must be 6 ASCII digits");
      }
      if (typeof params.displayName !== "string" || !isValidDisplayName(params.displayName)) {
        return validationFailure("invalidName", "displayName failed validation");
      }
      const args: Record<string, unknown> = {
        roomCode: params.roomCode,
        displayName: params.displayName,
      };
      const hostAddress = normalizeOptionalHostAddress(params.hostAddress);
      if (!hostAddress.ok) return hostAddress.reply;
      if (hostAddress.value !== undefined) args.hostAddress = hostAddress.value;
      if (params.port !== undefined) {
        if (hostAddress.value === undefined) {
          return validationFailure("invalidAddress", "hostAddress is required when port is provided");
        }
        if (!isValidPort(params.port, false)) {
          return validationFailure("invalidArgument", "port must be an integer in 1..65535");
        }
        args.port = params.port;
      }
      if (params.pathKind !== undefined) {
        if (!isTcpPathKind(params.pathKind)) {
          return validationFailure("v2InvalidPathKind", "TCP pathKind must be ethernet or wifi");
        }
        args.pathKind = params.pathKind;
      }
      const iface = normalizeOptionalInterface(params.interface);
      if (!iface.ok) return iface.reply;
      if (iface.value !== undefined) args.interface = iface.value;
      if (params.loopback !== undefined) {
        if (typeof params.loopback !== "boolean") {
          return validationFailure("invalidArgument", "loopback must be a boolean");
        }
        args.loopback = params.loopback;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.memberJoin, args);
    },

    async memberAddPath(params: RoomV2MemberAddPathParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params) || !isTcpPathKind(params.pathKind)) {
        return validationFailure("v2InvalidPathKind", "TCP pathKind must be ethernet or wifi");
      }
      const args: Record<string, unknown> = { pathKind: params.pathKind };
      const hostAddress = normalizeOptionalHostAddress(params.hostAddress);
      if (!hostAddress.ok) return hostAddress.reply;
      if (hostAddress.value !== undefined) args.hostAddress = hostAddress.value;
      if (params.port !== undefined) {
        if (!isValidPort(params.port, false)) {
          return validationFailure("invalidArgument", "port must be an integer in 1..65535");
        }
        args.port = params.port;
      }
      const iface = normalizeOptionalInterface(params.interface);
      if (!iface.ok) return iface.reply;
      if (iface.value !== undefined) args.interface = iface.value;
      if (params.loopback !== undefined) {
        if (typeof params.loopback !== "boolean") {
          return validationFailure("invalidArgument", "loopback must be a boolean");
        }
        args.loopback = params.loopback;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.memberAddPath, args);
    },

    async memberDropPath(params: RoomV2MemberDropPathParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params)) {
        return validationFailure("invalidArgument", "drop path params must be an object");
      }
      if (params.all !== undefined && typeof params.all !== "boolean") {
        return validationFailure("invalidArgument", "all must be a boolean");
      }
      const args: Record<string, unknown> = {};
      if (params.all === true) {
        args.all = true;
        if (params.pathKind !== undefined) {
          if (!isDropPathKind(params.pathKind)) {
            return validationFailure("v2InvalidPathKind", "pathKind must be ethernet, wifi, or bluetooth");
          }
          args.pathKind = params.pathKind;
        }
        if (params.instanceId !== undefined) {
          if (!isPositiveUInt64Decimal(params.instanceId)) {
            return validationFailure("invalidArgument", "instanceId must be a positive canonical decimal UInt64 string");
          }
          args.instanceId = params.instanceId;
        }
        return invokeRoomV2(invoker, ROOM_V2_COMMANDS.memberDropPath, args);
      }
      if (!isDropPathKind(params.pathKind)) {
        return validationFailure("v2InvalidPathKind", "pathKind must be ethernet, wifi, or bluetooth");
      }
      if (!isPositiveUInt64Decimal(params.instanceId)) {
        return validationFailure("invalidArgument", "instanceId must be a positive canonical decimal UInt64 string");
      }
      args.pathKind = params.pathKind;
      args.instanceId = params.instanceId;
      if (params.all === false) args.all = false;
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.memberDropPath, args);
    },

    async assignStation(params: RoomV2AssignStationParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params) || !isValidMemberId(params.memberId)) {
        return validationFailure("invalidMember", "memberId must be a positive 32-bit integer");
      }
      if (!isValidOptionalStation(params.station)) {
        return validationFailure("invalidStation", "station must be 0..5 or null");
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.assignStation, {
        memberId: params.memberId,
        station: params.station,
      });
    },

    async setReady(params: RoomV2SetReadyParams): Promise<RoomV2Reply> {
      if (!isPlainRecord(params) || typeof params.ready !== "boolean") {
        return validationFailure("invalidArgument", "ready must be a boolean");
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.setReady, { ready: params.ready });
    },

    async startMatch(params: RoomV2StartMatchParams = {}): Promise<RoomV2Reply> {
      if (!isPlainRecord(params)) {
        return validationFailure("invalidArgument", "startMatch params must be an object");
      }
      const args: Record<string, unknown> = {};
      if (params.matchId !== undefined) {
        if (!isValidMemberId(params.matchId)) {
          return validationFailure("invalidArgument", "matchId must be an integer >= 1");
        }
        args.matchId = params.matchId;
      }
      if (params.phase !== undefined) {
        if (!isStartPhase(params.phase)) {
          return validationFailure("invalidPhase", "phase must be auto or countdown");
        }
        args.phase = params.phase;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.startMatch, args);
    },

    async abortMatch(): Promise<RoomV2Reply> {
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.abortMatch);
    },

    async returnToLobby(): Promise<RoomV2Reply> {
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.returnToLobby);
    },

    async triggerSpaceEstop(params: RoomV2KeyScopeParams = {}): Promise<RoomV2Reply> {
      if (!isPlainRecord(params)) {
        return validationFailure("invalidArgument", "triggerSpaceEstop params must be an object");
      }
      const args: Record<string, unknown> = {};
      if (params.scope !== undefined) {
        if (!isKeyScope(params.scope)) {
          return validationFailure("invalidArgument", "scope must be global or foreground");
        }
        args.scope = params.scope;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.triggerSpaceEstop, args);
    },

    async triggerReturnDisable(params: RoomV2KeyScopeParams = {}): Promise<RoomV2Reply> {
      if (!isPlainRecord(params)) {
        return validationFailure("invalidArgument", "triggerReturnDisable params must be an object");
      }
      const args: Record<string, unknown> = {};
      if (params.scope !== undefined) {
        if (!isKeyScope(params.scope)) {
          return validationFailure("invalidArgument", "scope must be global or foreground");
        }
        args.scope = params.scope;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.triggerReturnDisable, args);
    },

    async resetLocalEstop(): Promise<RoomV2Reply> {
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.resetLocalEstop);
    },

    async poll(params: RoomV2PollParams = {}): Promise<RoomV2Reply> {
      if (!isPlainRecord(params)) {
        return validationFailure("invalidArgument", "poll params must be an object");
      }
      const args: Record<string, unknown> = {};
      if (params.force !== undefined) {
        if (typeof params.force !== "boolean") {
          return validationFailure("invalidArgument", "force must be a boolean");
        }
        args.force = params.force;
      }
      if (params.now !== undefined) {
        if (typeof params.now !== "number" || !Number.isFinite(params.now)) {
          return validationFailure("invalidArgument", "now must be a finite number");
        }
        args.now = params.now;
      }
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.poll, args);
    },

    async exportP7Bundle(params: RoomV2ExportP7BundleParams): Promise<RoomV2P7ExportOutcome> {
      if (
        !isPlainRecord(params) ||
        typeof params.directory !== "string" ||
        params.directory.includes("\0") ||
        params.directory.trim().length === 0
      ) {
        const reply = validationFailure("invalidArgument", "directory must be a non-empty path without NUL");
        return { ok: false, gateDisabled: false, code: "invalidArgument", detail: reply.detail, reply };
      }
      const args: Record<string, unknown> = { directory: params.directory.trim() };
      if (params.overwrite !== undefined) {
        if (typeof params.overwrite !== "boolean") {
          const reply = validationFailure("invalidArgument", "overwrite must be a boolean");
          return { ok: false, gateDisabled: false, code: "invalidArgument", detail: reply.detail, reply };
        }
        args.overwrite = params.overwrite;
      }
      if (params.writtenAt !== undefined) {
        if (
          typeof params.writtenAt !== "string" ||
          params.writtenAt.includes("\0") ||
          params.writtenAt.trim().length === 0
        ) {
          const reply = validationFailure("invalidArgument", "writtenAt must be a non-empty timestamp string");
          return { ok: false, gateDisabled: false, code: "invalidArgument", detail: reply.detail, reply };
        }
        args.writtenAt = params.writtenAt.trim();
      }
      const reply = await invokeRoomV2(invoker, ROOM_V2_COMMANDS.exportP7Bundle, args, { requireP7Export: true });
      if (reply.ok && reply.p7Export) {
        return { ok: true, summary: reply.p7Export, reply };
      }
      const code = reply.code ?? "bridgeError";
      return {
        ok: false,
        gateDisabled: isV2GateDisabledReply(reply),
        code,
        detail: reply.detail,
        reply,
      };
    },

    async stop(): Promise<RoomV2Reply> {
      return invokeRoomV2(invoker, ROOM_V2_COMMANDS.stop);
    },
  };
}

/** Default singleton invoking Tauri's `@tauri-apps/api/core::invoke`. */
export const roomV2Client: RoomV2Client = createRoomV2Client(invoke);

/** Standalone P7 evidence bundle export helper returning a discriminated outcome. */
export function exportRoomV2P7Bundle(
  params: RoomV2ExportP7BundleParams,
  invoker: RoomV2InvokeFn = invoke,
): Promise<RoomV2P7ExportOutcome> {
  return createRoomV2Client(invoker).exportP7Bundle(params);
}
