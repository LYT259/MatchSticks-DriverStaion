// Multiplayer Practice Room IPC & localization layer (ADR-0024).
// All 16 commands invoke Rust's `room::*` async handlers verbatim; safety & authority decisions live in CoreBridge.
import { invoke } from "@tauri-apps/api/core";
import type { GlobalStopState } from "./core";
import { format, registerTranslations, t } from "./i18n";
import { globalStopUnavailableMessage } from "./status";

export type RoomRole = "none" | "host" | "member";
export type RoomStage = "idle" | "joining" | "rejoining" | "inRoom" | "hostLost" | "hosting";
export type RoomLink = "idle" | "waiting" | "connecting" | "connected";
export type RoomPhaseName = "auto" | "transition" | "teleop";
export type RoomPhaseId = 0 | 1 | 2;
export type RoomStateKind = "lobby" | "armed" | "running" | "finished";
export type RoomEndReason = "completed" | "abortedByHost";
export type RoomRunStateKind = "idle" | "armed" | "running" | "finished" | "aborted";

export interface RoomBinding {
  kind: "any" | "loopback" | "interface" | "address";
  name?: string;
  address?: string;
}

export interface RoomMatchInterface {
  name: string;
  index: number;
  address: string;
  broadcast: string;
}

export type RoomProtocolVersion = "msrm-v1" | "msrm-v2" | "none";
export type RoomEvidenceSource = "localDirect" | "freshHeartbeat" | "hostReport" | "staleReport" | "unavailable";
export type RoomPresenceState = "online" | "offline" | "unknown";
export type RoomViewLinkKind = "ethernet" | "wifi" | "bluetooth" | "lan";
export type RoomViewLinkState = "available" | "connecting" | "down" | "protocolConflict";
export type RoomViewRobotConnection = "connected" | "disconnected" | "unknown";
export type RoomViewRobotLinkKind = "ethernet" | "wifi" | "unknown";
export type RoomViewEmergencyState = "latched" | "notLatched" | "unknown";

export interface RoomViewOS {
  family: "macOS" | "windows" | "linux" | "unknown" | string;
  version: string | null;
  distribution: string | null;
}

export interface RoomViewDevice {
  deviceID: string | null;
  displayName: string;
  os: RoomViewOS;
}

export interface RoomViewPresence {
  state: RoomPresenceState;
  evidence: RoomEvidenceSource;
  updatedAtMs: string | null;
  stale: boolean;
}

export interface RoomViewLink {
  peerMemberID: number;
  kind: RoomViewLinkKind;
  state: RoomViewLinkState;
  updatedAtMs: string | null;
  stale: boolean;
}

export interface RoomViewRobot {
  connection: RoomViewRobotConnection;
  linkKind: RoomViewRobotLinkKind;
  evidence: RoomEvidenceSource;
  updatedAtMs: string | null;
  stale: boolean;
}

export interface RoomViewEmergency {
  state: RoomViewEmergencyState;
  evidence: RoomEvidenceSource;
  originMemberID: number | null;
  incidentSequence: string | null;
  updatedAtMs: string | null;
  stale: boolean;
  lastKnownState: "latched" | "notLatched" | null;
}

export interface RoomViewMember {
  memberID: number;
  device: RoomViewDevice;
  isHost: boolean;
  station: number | null;
  ready: boolean;
  presence: RoomViewPresence;
  roomLinks: RoomViewLink[];
  robot: RoomViewRobot;
  emergency: RoomViewEmergency;
}

/** ADR-0031 P5 read-only room status contract (schemaVersion = 2). */
export interface RoomStateView {
  schemaVersion: number;
  roomID: string | null;
  roomCode: string | null;
  protocol: RoomProtocolVersion;
  localMemberID: number | null;
  revision: string;
  source: "v1Bridge" | "v2Authority" | "unavailable" | string;
  updatedAtMs: string | null;
  stale: boolean;
  members: RoomViewMember[];
}

export interface RoomLocalMember {
  name: string;
  station: number | null;
  isHost: boolean;
  isReady: boolean;
  editGrants: RoomPhaseName[];
  isConnected: boolean;
}

export interface RoomMember extends RoomLocalMember {
  id: number;
}

export interface RoomSchedule {
  autoSeconds: number;
  transitionSeconds: number;
  teleopSeconds: number;
}

export interface RoomParticipant {
  id: number;
  name: string;
  station: number;
}

export interface RoomSnapshotState {
  kind: RoomStateKind;
  matchID?: number;
  endReason?: RoomEndReason;
  participants?: RoomParticipant[];
}

export interface RoomSnapshot {
  roomCode: string;
  schedule: RoomSchedule;
  state: RoomSnapshotState;
  members: RoomMember[];
}

export interface RoomRun {
  state: RoomRunStateKind;
  matchID?: number;
  phase?: RoomPhaseName;
  startIn?: number;
  remaining?: number;
  phaseRemaining?: number;
  reason?: string;
  refusal?: string;
}

export interface RoomReady {
  consent: boolean;
  canReady: boolean;
  refusal?: string;
}

export interface RoomStart {
  canStart: boolean;
  refusal?: string;
  canAbort: boolean;
  canReturnToLobby: boolean;
}

export interface RoomEdit {
  auto: boolean;
  transition: boolean;
  teleop: boolean;
}

export interface RoomDiscoveryHit {
  roomCode: string;
  hostName: string;
  address: string;
  port: number;
}

export interface RoomDiscovery {
  running: boolean;
  hits: RoomDiscoveryHit[];
}

export interface RoomFailure {
  operation: string;
  code: string;
  detail?: string;
}

export interface RoomEvent {
  seq: number;
  kind: string;
  value?: string;
  detail?: string;
}

export interface RoomStatus {
  role: RoomRole;
  stage: RoomStage;
  roomCode?: string;
  port?: number;
  hostAddress?: string;
  hostName?: string;
  link: RoomLink;
  binding: RoomBinding;
  memberID?: number;
  local?: RoomLocalMember;
  snapshot?: RoomSnapshot;
  run: RoomRun;
  ready: RoomReady;
  start?: RoomStart;
  edit: RoomEdit;
  controlsLocked: boolean;
  discovery?: RoomDiscovery;
  lastError?: RoomFailure;
  events: RoomEvent[];
  /** ADR-0031 P5 versioned status view (additive; absent on legacy payloads). */
  view?: RoomStateView;
}

export interface RoomReply {
  ok: boolean;
  code?: string;
  detail?: string;
  room?: RoomStatus;
  roomCode?: string;
  roomPort?: number;
  interfaces?: RoomMatchInterface[];
}

export const ROOM_PHASES: { id: RoomPhaseId; key: RoomPhaseName; label: string }[] = [
  { id: 0, key: "auto", label: "自动阶段" },
  { id: 1, key: "transition", label: "过渡阶段" },
  { id: 2, key: "teleop", label: "遥控阶段" },
];

export const ROOM_STATIONS = [0, 1, 2, 3, 4, 5] as const;

export const idleRoomStatus: RoomStatus = {
  role: "none",
  stage: "idle",
  link: "idle",
  binding: { kind: "any" },
  run: { state: "idle" },
  ready: { consent: false, canReady: false, refusal: "notInRoom" },
  edit: { auto: false, transition: false, teleop: false },
  controlsLocked: false,
  events: [],
};

registerTranslations({
  // Error codes (ADR-0024 §9)
  "未知的房间命令。": "Unknown room command.",
  "命令参数格式无效，请重试。": "Malformed command arguments. Try again.",
  "房间码必须是 6 位数字（保留前导零）。": "Room code must be 6 ASCII digits (keep leading zeros).",
  "显示名不能为空，首尾不能有空格，且不超过 32 字节（不含控制字符）。": "Display name must be non-empty, up to 32 UTF-8 bytes, without leading/trailing whitespace or control characters.",
  "房主 IP 必须是点分 IPv4 地址（不带端口，不填域名）。": "Host IP must be a dotted IPv4 literal (no port or hostname).",
  "阶段参数无效。": "Invalid match phase.",
  "联盟站位参数无效。": "Invalid alliance station.",
  "阶段时长必须是 1 到 999 秒之间的整数。": "Phase duration must be an integer between 1 and 999 seconds.",
  "成员编号无效。": "Invalid member ID.",
  "当前不在任何房间内。": "Not currently in a room.",
  "当前已在房间内，请先离开或关闭当前房间。": "Already in a room. Leave or close the current room first.",
  "本机已处于建房状态。": "Already hosting a room.",
  "仅房主可执行此操作。": "Only the host can perform this action.",
  "当前房间不在大厅，无法执行此操作。": "Room is not in the lobby.",
  "房主失联，暂时无法发送房间命令。": "Host is unreachable; cannot send room commands.",
  "未找到对应房间码的房主，请先搜索房间或手动填写房主 IP。": "No host found for that room code. Search the LAN or enter the host IP manually.",
  "房主尚未准备就绪，不能发起同步开赛。": "Host must be ready before starting the match.",
  "指定的比赛网卡不存在或不可用，请刷新网卡列表后重试。": "Selected match interface is unavailable. Refresh interfaces and try again.",
  "当前系统不支持按网卡绑定，请改用自动路由。": "Named-interface binding is unsupported on this platform; use automatic routing.",
  "房间端口（19795）已被占用，无法开启或绑定房间。": "Room port (19795) is already in use.",
  "网络套接字创建或监听失败，请检查网络设置。": "Failed to open or listen on the room socket.",
  "局域网发现启动失败，可改用手动填写房主 IP。": "LAN discovery failed to start. You can enter the host IP manually.",
  "机器人已使能，请先失能后再准备。": "Robot is enabled. Disable first before readying up.",
  "已准备联机练习赛，控制权已交由联机时间表；取消准备后可手动控制。": "Ready for multiplayer practice; control is handed to the room timeline. Cancel ready to resume manual control.",
  "联机赛进行中（或武装倒数中），相关控制已锁定。": "A room match is armed or running; controls are locked.",
  "本机不是该房间的在册成员。": "This computer is not a registered member of this room.",
  "房间码不匹配，或该主机未开放房间。": "Room not found, or the host has closed the room.",
  "房间已满（最多 6 台 DS）。": "The room is full (maximum 6 DS units).",
  "你没有该阶段的时长编辑权限，或房间已离开大厅。": "You do not have permission to edit this phase, or the room is no longer in the lobby.",
  "该联盟站位已被其他成员占用。": "That alliance station is already occupied.",
  "未找到指定成员。": "Member not found.",
  "当前不允许开始比赛（房主需先准备且房间在大厅）。": "Cannot start match yet (host must be ready in the lobby).",
  "当前没有可中止的局次，或上一局尚未收尾。": "No active match to abort, or the previous match has not returned to the lobby.",
  "重连凭证已失效或已被移出房间。": "Reconnect token expired or member was removed from the room.",
  "房间请求字段无效。": "Invalid room request.",
  "等不到房主回应，请检查局域网连接、比赛网卡或房主 IP。": "No response from the host. Check the LAN link, match interface, or host IP.",
  "房主发来的房间状态不一致，出于安全已拒绝接入。": "Host sent an inconsistent room snapshot; connection rejected for safety.",
  "底层控制核心不可用。": "Core control bridge is unavailable.",
  "房间桥接返回异常，请重试。": "Unexpected room bridge response. Try again.",
  "房间操作被拒绝（%@）。": "Room request refused (%@).",

  // Abort reasons (ADR-0024 §10)
  "本机触发了失能（Return 或失能按钮）。": "Disabled locally (Return or Disable button).",
  "本机触发了急停（Space 或急停按钮）；急停复位仍需走既有人工流程。": "Local E-Stop triggered (Space or E-Stop button); reset E-Stop manually via the standard procedure.",
  "本机触发了自动阶段停机（A-Stop / Backspace）。": "Local autonomous stop (A-Stop / Backspace) triggered.",
  "应用退出，本机已安全失能。": "App quit; robot disabled safely.",
  "主窗口关闭，本机已安全失能。": "Window closed; robot disabled safely.",
  "系统进入睡眠，本机已失能并清空准备状态。": "System went to sleep; robot disabled and ready state cleared.",
  "系统锁屏，本机已失能并清空准备状态。": "Screen locked; robot disabled and ready state cleared.",
  "系统切换用户，本机已失能并清空准备状态。": "User switched; robot disabled and ready state cleared.",
  "显示器熄屏，本机已失能并清空准备状态。": "Display slept; robot disabled and ready state cleared.",
  "机器人通信断开，本机已失能。": "Robot communication lost; robot disabled.",
  "Driver Station 自动失能，本机已中止本轮联机练习。": "Driver Station auto-disabled; local room run aborted.",
  "机器人回传远端急停，本机已失能；清除急停前无法再次准备。": "Robot reported remote E-Stop; disabled until cleared.",
  "界面心跳看门狗触发，输出已冻结并中止本局。": "UI heartbeat watchdog tripped; outputs frozen and run aborted.",
  "全局停机键监听失效或回环豁免失效，本机已失能。": "Global stop listener or loopback exemption lost; robot disabled.",
  "到达开赛时刻时未通过本机安全门，本机未使能。": "Local safety gate refused at match start; robot stayed disabled.",
  "切入遥控阶段前未通过本机安全门，本机未再使能。": "Local safety gate refused before Teleop re-enable; robot stayed disabled.",
  "本机错过统一开赛时刻，未补入本局并保持失能。": "Missed the synchronized match start; did not join mid-match and stayed disabled.",
  "房主失联，本机已当场失能并中止本轮联机练习。": "Host connection lost; robot disabled immediately and room run aborted.",
  "房主已关闭房间，本机已失能并退出房间。": "Host closed the room; robot disabled and left the room.",
  "本机已被房主移出本局或房间，已当场失能。": "Removed from the match or room by the host; robot disabled immediately.",
  "房主状态自相矛盾，出于安全本机已失能并中止本局。": "Inconsistent host state detected; robot disabled and run aborted for safety.",
  "本机在比赛中途主动离开房间，已同步失能。": "Left the room during the match; robot disabled.",
  "触发安全停机，本机已失能并中止本局。": "Safety stop triggered; robot disabled and run aborted.",
  "本局已作废，本机已失能：%@": "Match aborted and robot disabled: %@",
  "起跑被本机安全门拒绝（本局已作废）：%@": "Match start refused by local safety gate (run aborted): %@",
  "遥控阶段再使能被本机安全门拒绝（本局已作废）：%@": "Teleop re-enable refused by local safety gate (run aborted): %@",

  // Room ended & readyWithdrawn
  "房主已关闭房间，本机已失能并退出。": "The host closed the room. Robot disabled and exited.",
  "与房主失联超时，本机已失能并退出房间。": "Lost contact with the host. Robot disabled and exited.",
  "已离开房间，本机保持失能。": "Left the room. Robot remains disabled.",
  "已被房主移出房间（或重连保留期已过期），本机已失能。": "Removed from the room by the host (or reconnect reservation expired). Robot disabled.",
  "房主发来不一致的状态，本机已安全失能并退出房间。": "Inconsistent state received from host. Robot disabled safely and exited.",
  "本机的 Ready 请求已被房主拒收，准备同意已收回。请确认状态后手动重新准备。": "Your Ready request was rejected by the host and consent was withdrawn. Check status and ready up manually again.",
  "房间已开赛且本机不在本轮参赛名单中，准备同意已收回。待回到大厅后请手动重新准备。": "The match started without this DS in the participant list; Ready consent was withdrawn. Ready up manually after returning to the lobby.",
  "本机当前不在房间内，准备同意已收回。重新入房后请手动准备。": "This DS is no longer in the room; Ready consent was withdrawn. Ready up manually after rejoining.",

  // Events
  "已创建房间并进入大厅": "Created room and entered lobby",
  "已退出房间": "Exited room",
  "已加入房间（成员 #%@）": "Joined room (member #%@)",
  "已凭原身份重连回房间": "Reattached to room with previous identity",
  "入房失败：%@": "Failed to join room: %@",
  "房间拒绝：%@": "Room rejected request: %@",
  "已武装第 #%@ 局，等待统一开赛": "Armed match #%@, waiting for synchronized start",
  "第 #%@ 局同步开赛": "Synchronized start for match #%@",
  "进入%@": "Entered %@",
  "错过第 #%@ 局开赛时刻": "Missed start for match #%@",
  "本局已完成": "Match completed",
  "房主已中止本局": "Match aborted by host",
  "本机中止：%@": "Local abort: %@",
  "房间安全中止：%@": "Room safety abort: %@",
  "房主失联，正在等待重连": "Host lost; waiting to reconnect",
  "开始局域网搜房": "Started LAN discovery",
  "发现房间主机": "Discovered room host",
  "准备同意已收回（需手动重新准备）": "Ready consent withdrawn (manual re-ready required)",

  // Station / Phase / Binding labels
  "自动阶段": "Autonomous",
  "过渡阶段": "Transition",
  "遥控阶段": "Teleop",
  "自动（按系统路由）": "Automatic (System Routing)",
  "本机回环": "Loopback",
});

/** Thin wrapper over all 16 ADR-0024 room Tauri commands. Never rejects; logs diagnostic detail only. */
async function invokeRoom(command: string, args?: Record<string, unknown>): Promise<RoomReply> {
  try {
    const reply = args ? await invoke<RoomReply>(command, args) : await invoke<RoomReply>(command);
    if (!reply || typeof reply !== "object" || typeof reply.ok !== "boolean") {
      console.warn(`[room] ${command} returned malformed reply`, reply);
      return { ok: false, code: "bridgeError" };
    }
    if (!reply.ok && reply.detail) {
      console.warn(`[room] ${command} failed (${reply.code ?? "unknown"}): ${reply.detail}`);
    }
    return reply;
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.warn(`[room] ${command} rejected: ${message}`);
    return { ok: false, code: "bridgeError" };
  }
}

export const roomApi = {
  status: () => invokeRoom("room_status"),
  interfaces: () => invokeRoom("room_interfaces"),
  hostCreate: (hostName: string, iface?: string | null) => {
    const args: Record<string, unknown> = { hostName };
    if (iface && iface.trim() !== "") args.interface = iface.trim();
    return invokeRoom("room_host_create", args);
  },
  discoveryStart: (roomCode: string) => invokeRoom("room_discovery_start", { roomCode }),
  discoveryCancel: () => invokeRoom("room_discovery_cancel"),
  join: (roomCode: string, name: string, hostIp?: string | null, iface?: string | null) => {
    const args: Record<string, unknown> = { roomCode, name };
    if (hostIp && hostIp.trim() !== "") args.hostIp = hostIp.trim();
    if (iface && iface.trim() !== "") args.interface = iface.trim();
    return invokeRoom("room_join", args);
  },
  leave: () => invokeRoom("room_leave"),
  kickMember: (memberId: number) => invokeRoom("room_kick_member", { memberId }),
  setReady: (ready: boolean) => invokeRoom("room_set_ready", { ready }),
  assignStation: (memberId: number, station: number | null) => invokeRoom("room_assign_station", { memberId, station }),
  setEditGrant: (memberId: number, phase: RoomPhaseId, allowed: boolean) =>
    invokeRoom("room_set_edit_grant", { memberId, phase, allowed }),
  setDuration: (phase: RoomPhaseId, seconds: number) => invokeRoom("room_set_duration", { phase, seconds }),
  startMatch: () => invokeRoom("room_start_match"),
  abortMatch: () => invokeRoom("room_abort_match"),
  returnToLobby: () => invokeRoom("room_return_to_lobby"),
  closeRoom: () => invokeRoom("room_close_room"),
};

/** Keeps only ASCII digits up to 6 characters, strictly preserving leading zeros as a string. */
export function sanitizeRoomCodeInput(raw: string): string {
  return raw.replace(/[^0-9]/g, "").slice(0, 6);
}

export function isValidRoomCode(code: string): boolean {
  return /^[0-9]{6}$/.test(code);
}

export function utf8ByteLength(text: string): number {
  if (typeof TextEncoder !== "undefined") return new TextEncoder().encode(text).length;
  return unescape(encodeURIComponent(text)).length;
}

/** Validates room display names per ADR-0024 §7: non-empty, <= 32 UTF-8 bytes, no leading/trailing whitespace, no control chars. */
export function isValidDisplayName(name: string): boolean {
  if (name.length === 0) return false;
  if (name.trim() !== name) return false;
  if (/[\x00-\x1f\x7f]/.test(name)) return false;
  return utf8ByteLength(name) <= 32;
}

/** Strict dotted IPv4 literal (no port, no hostname, no whitespace). */
export function isValidIPv4Literal(raw: string): boolean {
  const parts = raw.split(".");
  if (parts.length !== 4) return false;
  return parts.every((part) => {
    if (!/^[0-9]{1,3}$/.test(part)) return false;
    if (part.length > 1 && part.startsWith("0")) return false;
    const n = Number(part);
    return n >= 0 && n <= 255;
  });
}

export function isValidDuration(seconds: number): boolean {
  return Number.isInteger(seconds) && seconds >= 1 && seconds <= 999;
}

/** Strict canonical decimal UInt64 string check (0..18446744073709551615) without JS Number precision loss. */
const MAX_UINT64_STR = "18446744073709551615";
export function isValidUInt64Decimal(raw: unknown): raw is string {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > MAX_UINT64_STR.length) return false;
  if (raw.length > 1 && raw.startsWith("0")) return false;
  if (!/^[0-9]+$/.test(raw)) return false;
  if (raw.length === MAX_UINT64_STR.length && raw > MAX_UINT64_STR) return false;
  return true;
}

export function isValidUInt32Number(raw: unknown): raw is number {
  return typeof raw === "number" && Number.isInteger(raw) && raw >= 0 && raw <= 0xffffffff;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export function normalizeDeviceID(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  return UUID_RE.test(trimmed) ? trimmed.toLowerCase() : null;
}

/** Strict compatibility parser for ADR-0031 P5 `RoomStateView`. Rejects malformed payloads without guessing. */
export function parseRoomStateView(raw: unknown): RoomStateView | null {
  if (!raw || typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  if (obj.schemaVersion !== 2) return null;
  const protocol: RoomProtocolVersion =
    obj.protocol === "msrm-v1" || obj.protocol === "msrm-v2" || obj.protocol === "none"
      ? obj.protocol
      : "none";
  if (!isValidUInt64Decimal(obj.revision)) return null;
  const roomID = obj.roomID === null || obj.roomID === undefined
    ? null
    : isValidUInt64Decimal(obj.roomID)
      ? obj.roomID
      : null;
  const roomCode = typeof obj.roomCode === "string" ? obj.roomCode : null;
  const localMemberID = isValidUInt32Number(obj.localMemberID) && obj.localMemberID >= 1 ? obj.localMemberID : null;
  const source = typeof obj.source === "string" ? obj.source : "unavailable";
  const updatedAtMs = isValidUInt64Decimal(obj.updatedAtMs) ? obj.updatedAtMs : null;
  const stale = obj.stale === true;
  if (!Array.isArray(obj.members)) return null;

  const members: RoomViewMember[] = [];
  for (const item of obj.members) {
    if (!item || typeof item !== "object") continue;
    const m = item as Record<string, unknown>;
    if (!isValidUInt32Number(m.memberID) || m.memberID < 1) continue;
    const devRaw = (m.device && typeof m.device === "object" ? m.device : {}) as Record<string, unknown>;
    const osRaw = (devRaw.os && typeof devRaw.os === "object" ? devRaw.os : {}) as Record<string, unknown>;
    const os: RoomViewOS = {
      family: typeof osRaw.family === "string" && osRaw.family.length > 0 ? osRaw.family : "unknown",
      version: typeof osRaw.version === "string" && osRaw.version.length > 0 ? osRaw.version : null,
      distribution: typeof osRaw.distribution === "string" && osRaw.distribution.length > 0 ? osRaw.distribution : null,
    };
    const device: RoomViewDevice = {
      deviceID: normalizeDeviceID(devRaw.deviceID),
      displayName: typeof devRaw.displayName === "string" ? devRaw.displayName : `#${m.memberID}`,
      os,
    };
    const station =
      typeof m.station === "number" && Number.isInteger(m.station) && m.station >= 0 && m.station <= 5
        ? m.station
        : null;

    const presRaw = (m.presence && typeof m.presence === "object" ? m.presence : {}) as Record<string, unknown>;
    const presenceState: RoomPresenceState =
      presRaw.state === "online" || presRaw.state === "offline" || presRaw.state === "unknown"
        ? presRaw.state
        : "unknown";
    const presenceEvidence: RoomEvidenceSource = parseEvidence(presRaw.evidence);
    const presenceStale = presRaw.stale === true || presenceEvidence === "staleReport";
    const presence: RoomViewPresence = {
      state: presenceStale && presenceEvidence !== "localDirect" ? "unknown" : presenceState,
      evidence: presenceEvidence,
      updatedAtMs: isValidUInt64Decimal(presRaw.updatedAtMs) ? presRaw.updatedAtMs : null,
      stale: presenceStale,
    };

    const rawLinks = Array.isArray(m.roomLinks) ? m.roomLinks : [];
    const roomLinks: RoomViewLink[] = [];
    for (const l of rawLinks) {
      if (!l || typeof l !== "object") continue;
      const lr = l as Record<string, unknown>;
      if (!isValidUInt32Number(lr.peerMemberID) || lr.peerMemberID < 1 || lr.peerMemberID === m.memberID) continue;
      if (lr.kind !== "ethernet" && lr.kind !== "wifi" && lr.kind !== "bluetooth" && lr.kind !== "lan") continue;
      if (lr.state !== "available" && lr.state !== "connecting" && lr.state !== "down" && lr.state !== "protocolConflict") continue;
      roomLinks.push({
        peerMemberID: lr.peerMemberID,
        kind: lr.kind,
        state: lr.state,
        updatedAtMs: isValidUInt64Decimal(lr.updatedAtMs) ? lr.updatedAtMs : null,
        stale: lr.stale === true,
      });
    }

    const robRaw = (m.robot && typeof m.robot === "object" ? m.robot : {}) as Record<string, unknown>;
    const robotEvidence = parseEvidence(robRaw.evidence);
    const robotStale = robRaw.stale === true || robotEvidence === "staleReport";
    const robotConn: RoomViewRobotConnection =
      robRaw.connection === "connected" || robRaw.connection === "disconnected" || robRaw.connection === "unknown"
        ? robRaw.connection
        : "unknown";
    const robotLinkKind: RoomViewRobotLinkKind =
      robRaw.linkKind === "ethernet" || robRaw.linkKind === "wifi" || robRaw.linkKind === "unknown"
        ? robRaw.linkKind
        : "unknown";
    const robot: RoomViewRobot = {
      connection: robotStale && robotEvidence !== "localDirect" ? "unknown" : robotConn,
      linkKind: robotStale && robotEvidence !== "localDirect" ? "unknown" : robotLinkKind,
      evidence: robotEvidence,
      updatedAtMs: isValidUInt64Decimal(robRaw.updatedAtMs) ? robRaw.updatedAtMs : null,
      stale: robotStale,
    };

    const emRaw = (m.emergency && typeof m.emergency === "object" ? m.emergency : {}) as Record<string, unknown>;
    const emEvidence = parseEvidence(emRaw.evidence);
    const emStale = emRaw.stale === true || emEvidence === "staleReport";
    const emState: RoomViewEmergencyState =
      emRaw.state === "latched" || emRaw.state === "notLatched" || emRaw.state === "unknown"
        ? emRaw.state
        : "unknown";
    const lastKnownState: "latched" | "notLatched" | null =
      emRaw.lastKnownState === "latched" || emRaw.lastKnownState === "notLatched"
        ? emRaw.lastKnownState
        : null;
    const emergency: RoomViewEmergency = {
      state: emStale && emEvidence !== "localDirect" ? "unknown" : emState,
      evidence: emEvidence,
      originMemberID: isValidUInt32Number(emRaw.originMemberID) && emRaw.originMemberID >= 1 ? emRaw.originMemberID : null,
      incidentSequence: isValidUInt64Decimal(emRaw.incidentSequence) ? emRaw.incidentSequence : null,
      updatedAtMs: isValidUInt64Decimal(emRaw.updatedAtMs) ? emRaw.updatedAtMs : null,
      stale: emStale,
      lastKnownState,
    };

    members.push({
      memberID: m.memberID,
      device,
      isHost: m.isHost === true,
      station,
      ready: m.ready === true,
      presence,
      roomLinks,
      robot,
      emergency,
    });
  }

  return {
    schemaVersion: 2,
    roomID,
    roomCode,
    protocol,
    localMemberID,
    revision: obj.revision,
    source,
    updatedAtMs,
    stale,
    members,
  };
}

function parseEvidence(raw: unknown): RoomEvidenceSource {
  if (
    raw === "localDirect" ||
    raw === "freshHeartbeat" ||
    raw === "hostReport" ||
    raw === "staleReport" ||
    raw === "unavailable"
  ) {
    return raw;
  }
  return "unavailable";
}

export function stationAlliance(station: number | null): "red" | "blue" | "unassigned" {
  if (station === null) return "unassigned";
  return station >= 3 ? "blue" : "red";
}

export function stationLabel(station: number | null): string {
  switch (station) {
    case null: return t("未分配");
    case 0: return t("红 1");
    case 1: return t("红 2");
    case 2: return t("红 3");
    case 3: return t("蓝 1");
    case 4: return t("蓝 2");
    case 5: return t("蓝 3");
    default: return `#${station}`;
  }
}

export function phaseLabel(phase: RoomPhaseName | RoomPhaseId | string | undefined): string {
  switch (phase) {
    case 0:
    case "auto":
      return t("自动阶段");
    case 1:
    case "transition":
      return t("过渡阶段");
    case 2:
    case "teleop":
      return t("遥控阶段");
    default:
      return phase ? String(phase) : "—";
  }
}

export function bindingLabel(binding: RoomBinding | undefined): string {
  if (!binding) return t("自动（按系统路由）");
  switch (binding.kind) {
    case "interface":
      return binding.name ? (binding.address ? `${binding.name} · ${binding.address}` : binding.name) : t("自动（按系统路由）");
    case "address":
      return binding.address ?? t("自动（按系统路由）");
    case "loopback":
      return t("本机回环");
    case "any":
    default:
      return t("自动（按系统路由）");
  }
}

/** Maps any ADR-0024 §9 error / refusal code to localized operator text. Never outputs raw `detail`. */
export function roomErrorMessage(code: string | null | undefined, globalStopState: GlobalStopState = "notReported"): string {
  if (!code) return "";
  switch (code) {
    // Command validation
    case "unknownOperation": return t("未知的房间命令。");
    case "invalidArgument": return t("命令参数格式无效，请重试。");
    case "invalidRoomCode": return t("房间码必须是 6 位数字（保留前导零）。");
    case "invalidName": return t("显示名不能为空，首尾不能有空格，且不超过 32 字节（不含控制字符）。");
    case "invalidAddress": return t("房主 IP 必须是点分 IPv4 地址（不带端口，不填域名）。");
    case "invalidPhase": return t("阶段参数无效。");
    case "invalidStation": return t("联盟站位参数无效。");
    case "invalidDuration": return t("阶段时长必须是 1 到 999 秒之间的整数。");
    case "invalidMember": return t("成员编号无效。");
    // Local room state
    case "notInRoom": return t("当前不在任何房间内。");
    case "alreadyInRoom": return t("当前已在房间内，请先离开或关闭当前房间。");
    case "alreadyHosting": return t("本机已处于建房状态。");
    case "notHosting": return t("仅房主可执行此操作。");
    case "notInLobby": return t("当前房间不在大厅，无法执行此操作。");
    case "hostLost": return t("房主失联，暂时无法发送房间命令。");
    case "hostNotFound": return t("未找到对应房间码的房主，请先搜索房间或手动填写房主 IP。");
    case "hostNotReady": return t("房主尚未准备就绪，不能发起同步开赛。");
    // Interface & socket
    case "unknownInterface": return t("指定的比赛网卡不存在或不可用，请刷新网卡列表后重试。");
    case "interfaceUnsupported": return t("当前系统不支持按网卡绑定，请改用自动路由。");
    case "bindFailed": return t("房间端口（19795）已被占用，无法开启或绑定房间。");
    case "socketFailed": return t("网络套接字创建或监听失败，请检查网络设置。");
    case "discoveryFailed": return t("局域网发现启动失败，可改用手动填写房主 IP。");
    // Local safety gate
    case "remoteEstop": return t("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。");
    case "estopLatched": return t("急停已锁定；复位将请求重启机器人程序。");
    case "notConnected": return t("先在「连接」页配置机器人。");
    case "watchdogUnhealthy": return t("界面心跳异常，使能输出已冻结。");
    case "globalStopUnavailable": return globalStopUnavailableMessage(globalStopState);
    case "practiceActive": return t("Practice 进行中");
    case "enabled": return t("机器人已使能，请先失能后再准备。");
    case "configChanging": return t("正在应用连接配置，请稍后再使能。");
    case "modeChanged": return t("切换模式时已先失能；请确认新模式后再重新使能。");
    // Room occupancy
    case "roomReady": return t("已准备联机练习赛，控制权已交由联机时间表；取消准备后可手动控制。");
    case "roomMatchActive": return t("联机赛进行中（或武装倒数中），相关控制已锁定。");
    // Host authority rejections
    case "forbidden": return t("仅房主可执行此操作。");
    case "notAMember": return t("本机不是该房间的在册成员。");
    case "roomNotFound": return t("房间码不匹配，或该主机未开放房间。");
    case "roomFull": return t("房间已满（最多 6 台 DS）。");
    case "notEditable": return t("你没有该阶段的时长编辑权限，或房间已离开大厅。");
    case "stationOccupied": return t("该联盟站位已被其他成员占用。");
    case "unknownMember": return t("未找到指定成员。");
    case "startNotAllowed": return t("当前不允许开始比赛（房主需先准备且房间在大厅）。");
    case "noActiveMatch": return t("当前没有可中止的局次，或上一局尚未收尾。");
    case "unknownResumeToken": return t("重连凭证已失效或已被移出房间。");
    case "invalidRequest": return t("房间请求字段无效。");
    // Async join failures
    case "noResponse": return t("等不到房主回应，请检查局域网连接、比赛网卡或房主 IP。");
    case "inconsistentHost": return t("房主发来的房间状态不一致，出于安全已拒绝接入。");
    // Shell errors
    case "coreUnavailable": return t("底层控制核心不可用。");
    case "bridgeError": return t("房间桥接返回异常，请重试。");
    default: return format("房间操作被拒绝（%@）。", code);
  }
}

/** Maps ADR-0024 §10 `run.reason` (+ optional `run.refusal`) into clear operator copy. */
export function roomAbortReasonMessage(
  reason: string | null | undefined,
  refusal?: string | null,
  globalStopState: GlobalStopState = "notReported",
): string {
  if (reason === "startRefused") {
    const why = refusal ? roomErrorMessage(refusal, globalStopState) : t("到达开赛时刻时未通过本机安全门，本机未使能。");
    return format("起跑被本机安全门拒绝（本局已作废）：%@", why);
  }
  if (reason === "teleopRefused") {
    const why = refusal ? roomErrorMessage(refusal, globalStopState) : t("切入遥控阶段前未通过本机安全门，本机未再使能。");
    return format("遥控阶段再使能被本机安全门拒绝（本局已作废）：%@", why);
  }
  const detail = roomAbortReasonText(reason);
  return format("本局已作废，本机已失能：%@", detail);
}

export function roomAbortReasonText(reason: string | null | undefined): string {
  switch (reason) {
    case "localDisable": return t("本机触发了失能（Return 或失能按钮）。");
    case "localEstop": return t("本机触发了急停（Space 或急停按钮）；急停复位仍需走既有人工流程。");
    case "autonomousStop": return t("本机触发了自动阶段停机（A-Stop / Backspace）。");
    case "lifecycleAppQuit": return t("应用退出，本机已安全失能。");
    case "lifecycleWindowClosed": return t("主窗口关闭，本机已安全失能。");
    case "lifecycleSystemSleep": return t("系统进入睡眠，本机已失能并清空准备状态。");
    case "lifecycleScreenLocked": return t("系统锁屏，本机已失能并清空准备状态。");
    case "lifecycleUserSwitch": return t("系统切换用户，本机已失能并清空准备状态。");
    case "lifecycleDisplaySleep": return t("显示器熄屏，本机已失能并清空准备状态。");
    case "robotLinkLost": return t("机器人通信断开，本机已失能。");
    case "autoDisabled": return t("Driver Station 自动失能，本机已中止本轮联机练习。");
    case "remoteEstop": return t("机器人回传远端急停，本机已失能；清除急停前无法再次准备。");
    case "watchdog": return t("界面心跳看门狗触发，输出已冻结并中止本局。");
    case "globalStopLost": return t("全局停机键监听失效或回环豁免失效，本机已失能。");
    case "startRefused": return t("到达开赛时刻时未通过本机安全门，本机未使能。");
    case "teleopRefused": return t("切入遥控阶段前未通过本机安全门，本机未再使能。");
    case "startMissed": return t("本机错过统一开赛时刻，未补入本局并保持失能。");
    case "roomHostLost": return t("房主失联，本机已当场失能并中止本轮联机练习。");
    case "roomClosed": return t("房主已关闭房间，本机已失能并退出房间。");
    case "roomDroppedByHost": return t("本机已被房主移出本局或房间，已当场失能。");
    case "roomInconsistentHostState": return t("房主状态自相矛盾，出于安全本机已失能并中止本局。");
    case "roomLeftRoom": return t("本机在比赛中途主动离开房间，已同步失能。");
    case "safetyStop":
    default:
      return t("触发安全停机，本机已失能并中止本局。");
  }
}

export function roomEndedMessage(value: string | undefined): string {
  switch (value) {
    case "closedByHost": return t("房主已关闭房间，本机已失能并退出。");
    case "hostLost": return t("与房主失联超时，本机已失能并退出房间。");
    case "left": return t("已离开房间，本机保持失能。");
    case "reservationLost": return t("已被房主移出房间（或重连保留期已过期），本机已失能。");
    case "inconsistentHostState": return t("房主发来不一致的状态，本机已安全失能并退出房间。");
    default: return t("已退出房间");
  }
}

export function readyWithdrawnMessage(value: string | undefined): string {
  switch (value) {
    case "rejected": return t("本机的 Ready 请求已被房主拒收，准备同意已收回。请确认状态后手动重新准备。");
    case "notListed": return t("房间已开赛且本机不在本轮参赛名单中，准备同意已收回。待回到大厅后请手动重新准备。");
    case "notInRoom": return t("本机当前不在房间内，准备同意已收回。重新入房后请手动准备。");
    default: return t("准备同意已收回（需手动重新准备）");
  }
}

export function roomEventSummary(event: RoomEvent, globalStopState: GlobalStopState = "notReported"): string {
  switch (event.kind) {
    case "stage":
      return event.value === "hosting" ? t("已创建房间并进入大厅") : t("已退出房间");
    case "joined":
      return format("已加入房间（成员 #%@）", event.value ?? "?");
    case "reattached":
      return t("已凭原身份重连回房间");
    case "joinFailed":
      return format("入房失败：%@", roomErrorMessage(event.value, globalStopState));
    case "rejected":
      return format("房间拒绝：%@", roomErrorMessage(event.value, globalStopState));
    case "matchArmed":
      return format("已武装第 #%@ 局，等待统一开赛", event.value ?? "?");
    case "matchStarted":
      return format("第 #%@ 局同步开赛", event.value ?? "?");
    case "phaseChanged":
      return format("进入%@", phaseLabel(event.value));
    case "startMissed":
      return format("错过第 #%@ 局开赛时刻", event.value ?? "?");
    case "matchEnded":
      return event.value === "abortedByHost" ? t("房主已中止本局") : t("本局已完成");
    case "localAbort":
      return format("本机中止：%@", roomAbortReasonText(event.value));
    case "safetyAbort":
      return format("房间安全中止：%@", roomAbortReasonText(event.value));
    case "hostLost":
      return t("房主失联，正在等待重连");
    case "roomEnded":
      return roomEndedMessage(event.value);
    case "discovery":
      return event.value === "hit" ? t("发现房间主机") : t("开始局域网搜房");
    case "readyWithdrawn":
      return readyWithdrawnMessage(event.value);
    default:
      return event.kind;
  }
}

export function formatRoomClock(seconds: number | undefined): string {
  const safe = typeof seconds === "number" && Number.isFinite(seconds) ? Math.max(0, seconds) : 0;
  const whole = Math.ceil(safe);
  const mins = Math.floor(whole / 60);
  const secs = whole % 60;
  return `${mins}:${String(secs).padStart(2, "0")}`;
}

export function formatTenths(seconds: number | undefined): string {
  const safe = typeof seconds === "number" && Number.isFinite(seconds) ? Math.max(0, seconds) : 0;
  return `${safe.toFixed(1)} s`;
}
