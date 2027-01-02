import { useEffect, useMemo, useRef, useState } from "react";
import { Panel } from "../components/Panel";
import { PracticeRoomTopology } from "../components/PracticeRoomTopology";
import { PracticeRoomTopologyPreview } from "../components/PracticeRoomTopologyPreview";
import { format, isChinese, registerTranslations, t } from "../i18n";
import {
  buildLiveRoomTopology,
  type TopologyPreviewScenarioId,
} from "../roomTopology";
import {
  ROOM_PHASES,
  ROOM_STATIONS,
  bindingLabel,
  formatRoomClock,
  formatTenths,
  idleRoomStatus,
  isValidDisplayName,
  isValidDuration,
  isValidIPv4Literal,
  isValidRoomCode,
  phaseLabel,
  readyWithdrawnMessage,
  roomAbortReasonMessage,
  roomApi,
  roomEndedMessage,
  roomErrorMessage,
  roomEventSummary,
  sanitizeRoomCodeInput,
  stationAlliance,
  stationLabel,
  utf8ByteLength,
  type RoomEvent,
  type RoomMatchInterface,
  type RoomMember,
  type RoomPhaseId,
  type RoomPhaseName,
  type RoomReply,
  type RoomStatus,
} from "../room";
import { Symbol } from "../symbols/Symbol";
import type { PageProps } from "./types";
import "./PracticeRoom.css";

registerTranslations({
  // Entry & identity
  "本机信息与比赛网卡": "This DS & Match Interface",
  "房间通信独立于机器人控制与 Radio 配置，不修改任何 Radio 参数（端口 19795）。": "Room traffic stays separate from robot control and never writes to the radio (port 19795).",
  "本机显示名": "Display Name",
  "例如 Team 1234": "e.g. Team 1234",
  "%d/32 字节": "%d/32 B",
  "比赛网卡": "Match Network Interface",
  "刷新网卡": "Refresh Interfaces",
  "当前系统未枚举独立网卡，将自动按系统路由收发。": "No separate physical interfaces enumerated on this platform; automatic system routing will be used.",
  "读取网卡列表失败，将暂用自动路由；可点击「刷新网卡」重试。": "Failed to load network interfaces; automatic routing will be used. Click Refresh Interfaces to retry.",
  "创建房间": "Create a Room",
  "由本机担任房主；房主同样可以驾驶本队机器人。": "Host from this computer; the host can still drive its own robot.",
  "将生成 6 位数字房间码（保留前导零），其他 DS 可在局域网凭码发现或填本机 IP 加入。": "Generates a 6-digit room code (keeping leading zeros) for LAN discovery or direct IP join.",
  "创建练习房间": "Create Practice Room",
  "加入房间": "Join a Room",
  "输入房主提供的 6 位数字房间码，搜索局域网或手填房主 IP。": "Enter the host's 6-digit room code, search the LAN, or enter the host IP.",
  "6 位数字房间码": "6-Digit Room Code",
  "例如 001234": "e.g. 001234",
  "已输入 %d/6 位": "%d/6 digits",
  "搜索房间": "Search LAN",
  "停止搜索": "Stop Search",
  "查房中…": "Searching LAN…",
  "已发现的房主": "Discovered Hosts",
  "加入此房间": "Join",
  "未在局域网找到房间码 %@（房间不存在、房主已关闭或比赛网卡不在同网段）。可重试搜索，或在下方手动填写房主 IP。":
    "No host found on LAN for code %@ (room may not exist, host closed it, or match interface is on another subnet). Retry search or enter the host IP below.",
  "未在局域网找到该房间（房间不存在、房主已关闭或比赛网卡不在同网段）。可重试搜索，或在下方手动填写房主 IP。":
    "No host found on LAN (room may not exist, host closed it, or match interface is on another subnet). Retry search or enter the host IP below.",
  "手动填写房主 IP（可选兜底）": "Host IP Address (optional fallback)",
  "例如 192.168.1.20（留空则用搜房结果）": "e.g. 192.168.1.20 (leave blank to use LAN discovery)",
  "请先搜索房间或填写房主 IPv4 地址。": "Search the LAN first or enter the host IPv4 address.",
  "正在加入房间…": "Joining Room…",
  "正在重新连接房间…": "Reconnecting to Room…",
  "等待房主确认入房，期间本机保持失能。": "Waiting for host confirmation; robot stays disabled.",
  "取消并离开": "Cancel & Leave",

  // Banners & alerts
  "房主已失联": "Host Unreachable",
  "本机已当场失能并清空准备状态，正留在房间等待房主恢复；重连后将保持失能与未准备状态。":
    "Robot disabled immediately and ready state cleared. Staying in the room to wait for the host; after reconnecting you will remain disabled and not ready.",
  "正在重新连接房间": "Reconnecting to Room",
  "与房主连接已中断，正在凭原身份尝试重连；期间本机保持失能与未准备状态，房间内容为断线前快照。":
    "Connection to the host was interrupted; attempting to reattach with your previous identity. Your robot stays disabled and not ready; displayed room data is a pre-disconnect snapshot.",
  "准备同意已收回": "Ready Consent Withdrawn",
  "知道了": "Dismiss",
  "本机局次已作废": "Local Match Run Aborted",
  "控制权锁定至本轮房间比赛结束；回到大厅或重连后将保持失能、未准备，等待下一轮。":
    "Controls remain locked until this room match ends; after returning to the lobby or reconnecting, the robot stays disabled and not ready for the next round.",
  "本机已失能且未准备，可确认安全后等待下一轮。": "Robot is disabled and not ready; verify safety before the next round.",
  "房间状态提示": "Room Notice",
  "房间操作失败": "Room Action Failed",

  // Lobby & header
  "练习房间": "Practice Room",
  "房间码": "Room Code",
  "复制房间码": "Copy Code",
  "已复制": "Copied",
  "房主": "Host",
  "参赛队员": "Participant",
  "本机": "This DS",
  "主持中": "Hosting",
  "重连中": "Reconnecting",
  "等待重连": "Reconnecting",
  "连接中": "Connecting",
  "链路空闲": "Idle",
  "关闭房间": "Close Room",
  "离开房间": "Leave Room",
  "本机准备与同步开赛": "Local Ready & Synchronized Start",
  "房主只下发共同时间表与统一开赛时刻，是否使能完全由本机安全门裁决。":
    "The host only broadcasts the shared schedule and start time; enabling is always decided by your local safety gate.",
  "已准备": "Ready",
  "未准备": "Not Ready",
  "等待房主确认准备…": "Waiting for host to confirm ready…",
  "准备就绪": "Ready Up",
  "取消准备": "Cancel Ready",
  "开始比赛": "Start Match",
  "等待房主发起同步开赛": "Waiting for host to start the match",
  "本轮已准备：%d 台 DS": "Ready this round: %d DS",
  "还没有 DS 准备就绪": "No DS is ready yet",

  // Members & stations
  "成员与站位": "Members & Stations",
  "房主可在大厅分配站位或移出成员；其他成员只读。离线成员会短暂保留席位等待重连。":
    "The host can assign stations or remove members in the lobby; offline members keep their station briefly while reconnecting.",
  "已失联（保留席位）": "Offline (seat kept)",
  "%@ · 已由 %@ 使用": "%@ · Taken by %@",
  "%@ 联盟站位": "%@ alliance station",
  "移出": "Remove",
  "移出成员 %@": "Remove %@",

  // Schedule & edit grants
  "共同比赛时间表": "Shared Match Schedule",
  "全房间共用同一组时长（1–999 秒）；获授权成员可修改对应阶段。": "All room members share these durations (1–999 s); granted members can edit their phases.",
  "总时长 %@": "Total %@",
  "只读": "Read-only",
  "秒": "s",
  "减少%@时长": "Decrease %@ duration",
  "增加%@时长": "Increase %@ duration",
  "%@时长（秒）": "%@ duration (seconds)",
  "按成员授权": "Edit Permissions by Member",
  "仅房主可按成员与阶段授予或撤销时长编辑权。": "Only the host can grant or revoke duration edit permissions per member and phase.",
  "房间中还没有其他成员。": "No other members in the room yet.",
  "成员": "Member",
  "允许 %@ 修改%@": "Allow %@ to edit %@",

  // Match armed / running / finished
  "第 #%d 局": "Match #%d",
  "同步开赛倒数": "Synchronized Start Countdown",
  "比赛进行中": "Match Running",
  "本轮已结束": "Round Finished",
  "距离统一开赛": "Starts In",
  "本机已武装，到达开赛时刻前将再次检查本机安全门。": "Armed for start; your local safety gate will be checked again at start time.",
  "本机未参与本轮（全程零使能）": "Not participating this round (stays disabled)",
  "等待本轮比赛结束并返回大厅后，可参与下一轮。": "Wait for this round to finish and return to the lobby for the next round.",
  "本机已中止本轮（保持失能），正等待房间内其他成员结束本局。": "Local run aborted (robot stays disabled); waiting for the rest of the room to finish this match.",
  "本机比赛计时已结束（已失能），正在等待房主同步结算…": "Local match timer finished (disabled); waiting for host finalization…",
  "正在同步房间阶段状态…": "Synchronizing room match state…",
  "当前阶段": "Current Phase",
  "本阶段剩余": "Phase Remaining",
  "本局剩余": "Match Remaining",
  "本机停机随时优先：按 Return 失能，按 Space 急停，自动阶段按 Backspace 停机。":
    "Local stop always takes priority: Return disables, Space E-Stops, Backspace triggers A-Stop in Auto.",
  "本机停机随时优先：全局停机监听未就绪，请使用底部按钮失能或急停。":
    "Local stop always takes priority: global stop listener unavailable — use the bottom Disable or E-Stop buttons.",
  "中止本局": "Abort Match",
  "返回大厅": "Return to Lobby",
  "等待房主返回大厅…": "Waiting for host to return to lobby…",
  "本轮联机练习已正常完成。": "Multiplayer practice round completed.",
  "房主已中止本轮比赛。": "The host aborted this round.",
  "所有参赛 DS 已失能并清空准备状态，等待返回大厅开始下一轮。": "All participating DS units are disabled and un-readied. Return to the lobby for the next round.",
  "参赛名单": "Participants",
  "本轮无参赛记录。": "No participants recorded.",

  // Events drawer
  "房间事件（%d）": "Room Events (%d)",
  "暂无房间事件。": "No room events yet.",

  // Confirmations
  "确认关闭房间？": "Close this room?",
  "关闭后所有成员会立即失能并退出房间。": "All members will immediately disable and exit the room.",
  "确认移出成员？": "Remove member?",
  "将把 %@ 移出房间并作废其重连凭证；若在比赛中将当场失能。": "%@ will be removed from the room and their reconnect token revoked. If in a match, they will disable immediately.",
  "确认移出": "Remove Member",
  "确认在比赛中离开房间？": "Leave room during match?",
  "比赛中离开房间会当场失能本机并中止本轮联机练习。": "Leaving during a match immediately disables your robot and aborts your local run.",
  "确认离开": "Leave Room",
  "等待同步房间状态…": "Waiting for room snapshot…",

  // Topology panel & isolated preview entry
  "房间拓扑与联盟站位": "Room Topology & Alliance Stations",
  "直观展示当前房间成员、联盟分配与实际连接状态；未接入协议的远端机器人与多路细节按未知/实况显示。":
    "Visualizes current room members, alliance stations, and live links; remote robot and multi-link fields stay honest until reported by protocol.",
  "新版可视化布局预览（模拟数据）": "Next-Gen Topology Layout Preview (Simulated Data)",
  "查看未分配虚线圆圈、多系统图标、机器人外侧链路与三路通信的隔离演示；不影响真实联机、机器人连接或急停。":
    "Explore the dashed unassigned circle, OS badges, outer robot links, and 3-way transports with isolated mock data. Does not affect live rooms, robot connections, or E-Stop.",
  "打开模拟预览": "Open Mock Preview",
  "MSRM v2 房间": "MSRM v2 Room",
  "MSRM v1 房间": "MSRM v1 Room",
  "快照已过期": "Snapshot Stale",
});

const NAME_STORAGE_KEY = "matchsticks.driverStaion.roomDisplayName";

function loadSavedName(): string {
  try {
    return localStorage.getItem(NAME_STORAGE_KEY) ?? "";
  } catch {
    return "";
  }
}

function saveName(name: string): void {
  try {
    localStorage.setItem(NAME_STORAGE_KEY, name);
  } catch {
    /* storage unavailable */
  }
}

function defaultDisplayName(team: number): string {
  return team > 0 ? `Team ${team}` : "Driver Station";
}

function findLatestEvent(events: RoomEvent[], kind: string): RoomEvent | undefined {
  for (let i = events.length - 1; i >= 0; i -= 1) {
    if (events[i].kind === kind) return events[i];
  }
  return undefined;
}

function linkStatusText(room: RoomStatus): string {
  if (room.stage === "hostLost") return t("房主失联");
  if (room.stage === "rejoining") return t("重连中");
  if (room.role === "host") return t("主持中");
  switch (room.link) {
    case "connected": return t("已连接");
    case "connecting": return t("连接中");
    case "waiting": return t("等待重连");
    case "idle":
    default:
      return t("链路空闲");
  }
}

function linkTone(room: RoomStatus): "tone-success" | "tone-warning" | "tone-accent" | "secondary" {
  if (room.stage === "hostLost" || room.stage === "rejoining") return "tone-warning";
  if (room.role === "host") return "tone-accent";
  if (room.link === "connected") return "tone-success";
  if (room.link === "connecting" || room.link === "waiting") return "tone-warning";
  return "secondary";
}

function grantPhaseHeader(phase: RoomPhaseName): string {
  if (isChinese()) {
    if (phase === "auto") return "自动";
    if (phase === "transition") return "过渡";
    return "遥控";
  }
  if (phase === "auto") return "Auto";
  if (phase === "transition") return "Trans.";
  return "Teleop";
}

function isLocalMember(member: RoomMember, room: RoomStatus): boolean {
  if (room.role === "host") return member.isHost;
  return room.memberID !== undefined && member.id === room.memberID;
}

function scheduleSeconds(room: RoomStatus, key: RoomPhaseName): number {
  const s = room.snapshot?.schedule;
  if (!s) return 0;
  if (key === "auto") return s.autoSeconds;
  if (key === "transition") return s.transitionSeconds;
  return s.teleopSeconds;
}

type ConfirmState =
  | { kind: "close" }
  | { kind: "leaveActive" }
  | { kind: "kick"; member: { id: number; name: string } };

interface DismissedLastError {
  operation: string;
  code: string;
  seq: number;
}

interface RoomUiSession {
  dismissedWithdrawnSeq: number;
  dismissedEndedSeq: number;
  dismissedJoinFailSeq: number;
  dismissedRejectedSeq: number;
  dismissedLastError: DismissedLastError | null;
  lastSearchedCode: string | null;
}

function createEmptyRoomUiSession(): RoomUiSession {
  return {
    dismissedWithdrawnSeq: 0,
    dismissedEndedSeq: 0,
    dismissedJoinFailSeq: 0,
    dismissedRejectedSeq: 0,
    dismissedLastError: null,
    lastSearchedCode: null,
  };
}

// Persists banner dismissal watermarks and last searched room code across tab switches (unmount/remount).
let roomUiSession: RoomUiSession = createEmptyRoomUiSession();

/** Test-only helper to clear module-level PracticeRoom UI session state between isolated tests. */
export function resetRoomUiSessionForTests(): void {
  roomUiSession = createEmptyRoomUiSession();
}

function computeLastErrorSeq(room: RoomStatus): number {
  if (!room.lastError) return 0;
  const { operation, code } = room.lastError;
  for (let i = room.events.length - 1; i >= 0; i -= 1) {
    const ev = room.events[i];
    if (
      (ev.kind === "rejected" && ev.value === code && (!ev.detail || ev.detail === operation)) ||
      (ev.kind === "joinFailed" && operation === "join" && ev.value === code)
    ) {
      return ev.seq;
    }
  }
  return 0;
}

function resolveActiveConfirm(confirm: ConfirmState | null, room: RoomStatus): ConfirmState | null {
  if (!confirm) return null;
  if (confirm.kind === "close") {
    return room.role === "host" ? confirm : null;
  }
  if (confirm.kind === "leaveActive") {
    const activeMatch = room.run.state === "armed" || room.run.state === "running";
    const inActiveStage = room.stage === "inRoom";
    return room.role === "member" && inActiveStage && activeMatch ? confirm : null;
  }
  if (room.role !== "host") return null;
  const members = room.snapshot?.members ?? [];
  return members.some((m) => m.id === confirm.member.id) ? confirm : null;
}

export interface PracticeRoomPageProps extends PageProps {
  /** Strictly for `?reference=1` visual verification captures; never set in live mode. */
  initialPreviewScenario?: TopologyPreviewScenarioId | null;
}

/** Real Multiplayer Practice Room page wired to ADR-0024 Tauri commands and CoreStatus.room. */
export function PracticeRoomPage({ status, derived, onNavigate, initialPreviewScenario = null }: PracticeRoomPageProps) {
  const room = status.room ?? idleRoomStatus;
  const [previewScenario, setPreviewScenario] = useState<TopologyPreviewScenarioId | null>(initialPreviewScenario);
  const [nameState, setNameState] = useState<{ value: string; edited: boolean }>(() => {
    const saved = loadSavedName();
    return { value: saved || defaultDisplayName(status.team), edited: saved.length > 0 };
  });
  const displayName = nameState.value;
  const [roomCodeInput, setRoomCodeInput] = useState<string>("");
  const [hostIpInput, setHostIpInput] = useState<string>("");
  const [selectedInterface, setSelectedInterface] = useState<string>("");
  const [interfaces, setInterfaces] = useState<RoomMatchInterface[]>([]);
  const [interfacesStatus, setInterfacesStatus] = useState<"loading" | "loaded" | "error">("loading");
  const [normalPendingCount, setNormalPendingCount] = useState<number>(0);
  const normalBusy = normalPendingCount > 0;
  const [copiedCode, setCopiedCode] = useState<boolean>(false);
  const [eventsOpen, setEventsOpen] = useState<boolean>(false);
  const [confirm, setConfirm] = useState<ConfirmState | null>(null);
  const [durationDrafts, setDurationDrafts] = useState<Partial<Record<RoomPhaseName, string>>>({});
  const [durationError, setDurationError] = useState<string | null>(null);
  const [commandError, setCommandError] = useState<{ code: string; text: string } | null>(null);
  const [, setSessionTick] = useState<number>(0);
  const copyTimerRef = useRef<number | null>(null);

  const inActiveRoomStage = room.stage === "hosting" || room.stage === "inRoom";
  const roomSessionKey = `${room.role}|${room.snapshot?.roomCode ?? room.roomCode ?? ""}`;
  const snapshotStateKey = room.snapshot?.state.kind ?? "none";
  const editAuto = inActiveRoomStage && Boolean(room.edit.auto);
  const editTransition = inActiveRoomStage && Boolean(room.edit.transition);
  const editTeleop = inActiveRoomStage && Boolean(room.edit.teleop);
  const activeConfirm = resolveActiveConfirm(confirm, room);

  const mutateSession = (fn: (session: RoomUiSession) => void) => {
    fn(roomUiSession);
    setSessionTick((n) => n + 1);
  };

  const clearCopyTimer = () => {
    if (copyTimerRef.current !== null) {
      window.clearTimeout(copyTimerRef.current);
      copyTimerRef.current = null;
    }
  };

  useEffect(() => () => clearCopyTimer(), []);

  // Live room always takes priority: automatically exit isolated preview if entering a real room.
  useEffect(() => {
    if (room.role !== "none" && previewScenario !== null) {
      setPreviewScenario(null);
    }
  }, [room.role, previewScenario]);

  const liveTopology = useMemo(() => buildLiveRoomTopology(room, status), [room, status]);

  // Follow team number automatically until the operator edits their display name manually.
  useEffect(() => {
    if (!nameState.edited && status.team > 0) {
      setNameState((prev) => (prev.edited ? prev : { value: defaultDisplayName(status.team), edited: false }));
    }
  }, [nameState.edited, status.team]);

  // Reset transient local UI state when changing rooms or exiting a room.
  const prevSessionKeyRef = useRef<string>(roomSessionKey);
  useEffect(() => {
    if (prevSessionKeyRef.current !== roomSessionKey) {
      prevSessionKeyRef.current = roomSessionKey;
      setConfirm(null);
      setDurationDrafts({});
      setDurationError(null);
      setCommandError(null);
      clearCopyTimer();
      setCopiedCode(false);
    }
  }, [roomSessionKey]);

  // Reset schedule drafts/errors when room snapshot transitions between lobby / armed / running / finished.
  const prevSnapshotKindRef = useRef<string>(snapshotStateKey);
  useEffect(() => {
    if (prevSnapshotKindRef.current !== snapshotStateKey) {
      prevSnapshotKindRef.current = snapshotStateKey;
      setDurationDrafts({});
      setDurationError(null);
      setConfirm((prev) => (prev?.kind === "leaveActive" ? null : prev));
    }
  }, [snapshotStateKey]);

  // Clear stale confirmation state when the target member departs or role/match state no longer permits it.
  useEffect(() => {
    if (confirm && !activeConfirm) {
      setConfirm(null);
    }
  }, [confirm, activeConfirm]);

  // Allow dismissing confirmation modals with Escape.
  useEffect(() => {
    if (!activeConfirm || typeof window === "undefined" || typeof window.addEventListener !== "function") return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        setConfirm(null);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [activeConfirm]);

  // Prune duration drafts immediately when phase edit permission is revoked or room leaves active stage.
  useEffect(() => {
    setDurationDrafts((prev) => {
      let changed = false;
      const next = { ...prev };
      if (!editAuto && "auto" in next) { delete next.auto; changed = true; }
      if (!editTransition && "transition" in next) { delete next.transition; changed = true; }
      if (!editTeleop && "teleop" in next) { delete next.teleop; changed = true; }
      return changed ? next : prev;
    });
    if (!editAuto && !editTransition && !editTeleop) {
      setDurationError(null);
    }
  }, [editAuto, editTransition, editTeleop]);

  // Fetch available match interfaces when mounting the page.
  const refreshInterfaces = async () => {
    try {
      const reply = await roomApi.interfaces();
      if (reply.ok && Array.isArray(reply.interfaces)) {
        setInterfaces(reply.interfaces);
        setInterfacesStatus("loaded");
        if (selectedInterface && !reply.interfaces.some((item) => item.name === selectedInterface)) {
          setSelectedInterface("");
        }
      } else {
        setInterfacesStatus("error");
      }
    } catch {
      setInterfacesStatus("error");
    }
  };

  useEffect(() => {
    refreshInterfaces().catch(() => undefined);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // Reference-counted runner for normal room mutations (never blocks escape/safety actions).
  const runNormalAction = async (fn: () => Promise<RoomReply>): Promise<RoomReply> => {
    setNormalPendingCount((c) => c + 1);
    setCommandError(null);
    try {
      const reply = await fn();
      if (!reply.ok) {
        const code = reply.code ?? "bridgeError";
        setCommandError({ code, text: roomErrorMessage(code, status.globalStopState) });
      }
      return reply;
    } finally {
      setNormalPendingCount((c) => Math.max(0, c - 1));
    }
  };

  // Dedicated non-blocking channel for safety/escape actions (cancel ready, leave, close, abort, stop search).
  const runEscapeAction = async (fn: () => Promise<RoomReply>): Promise<RoomReply> => {
    setCommandError(null);
    const reply = await fn();
    if (!reply.ok) {
      const code = reply.code ?? "bridgeError";
      setCommandError({ code, text: roomErrorMessage(code, status.globalStopState) });
    }
    return reply;
  };

  const handleNameChange = (value: string) => {
    setNameState({ value, edited: true });
    if (isValidDisplayName(value)) saveName(value);
  };

  const nameValid = isValidDisplayName(displayName);
  const nameBytes = utf8ByteLength(displayName);
  const codeValid = isValidRoomCode(roomCodeInput);
  const hostIpTrimmed = hostIpInput.trim();
  const hostIpValid = hostIpTrimmed === "" || isValidIPv4Literal(hostIpTrimmed);

  const discovery = room.discovery;
  const discoveryHits = discovery?.hits ?? [];
  const matchingHits = codeValid ? discoveryHits.filter((hit) => hit.roomCode === roomCodeInput) : discoveryHits;
  const discoveryFinishedEmpty = Boolean(
    discovery &&
    !discovery.running &&
    matchingHits.length === 0 &&
    (roomUiSession.lastSearchedCode !== null
      ? roomUiSession.lastSearchedCode === roomCodeInput
      : roomCodeInput.length === 0 && discoveryHits.length === 0),
  );
  const canJoinWithCurrentInput = codeValid && nameValid && hostIpValid && (hostIpTrimmed !== "" || matchingHits.length > 0);

  // Derived event banners (never display raw `detail` to operator).
  const latestWithdrawn = findLatestEvent(room.events, "readyWithdrawn");
  const showWithdrawnBanner = Boolean(latestWithdrawn && latestWithdrawn.seq > roomUiSession.dismissedWithdrawnSeq);

  const latestEnded = findLatestEvent(room.events, "roomEnded");
  const showEndedBanner = Boolean(
    room.role === "none" && latestEnded && latestEnded.value !== "left" && latestEnded.seq > roomUiSession.dismissedEndedSeq,
  );

  const latestJoinFailed = findLatestEvent(room.events, "joinFailed");
  const showJoinFailedBanner = Boolean(
    room.role === "none" && latestJoinFailed && latestJoinFailed.seq > roomUiSession.dismissedJoinFailSeq,
  );

  const latestAsyncRejected = (() => {
    for (let i = room.events.length - 1; i >= 0; i -= 1) {
      const ev = room.events[i];
      if (ev.kind === "rejected" && !ev.detail) return ev;
    }
    return undefined;
  })();
  const showAsyncRejectedBanner = Boolean(latestAsyncRejected && latestAsyncRejected.seq > roomUiSession.dismissedRejectedSeq);

  const lastErrorSeq = computeLastErrorSeq(room);
  const lastErrorDismissed = Boolean(
    room.lastError &&
    roomUiSession.dismissedLastError &&
    roomUiSession.dismissedLastError.operation === room.lastError.operation &&
    roomUiSession.dismissedLastError.code === room.lastError.code &&
    lastErrorSeq <= roomUiSession.dismissedLastError.seq,
  );
  const showLastErrorBanner = Boolean(
    !commandError &&
    !showJoinFailedBanner &&
    !showAsyncRejectedBanner &&
    room.lastError &&
    !lastErrorDismissed,
  );

  const dismissCurrentLastError = (s: RoomUiSession) => {
    if (!room.lastError) return;
    s.dismissedLastError = {
      operation: room.lastError.operation,
      code: room.lastError.code,
      seq: lastErrorSeq,
    };
  };

  const effectiveErrorBanner = commandError
    ? {
      text: commandError.text,
      onDismiss: () => {
        const dismissedCode = commandError.code;
        setCommandError(null);
        if (room.lastError && room.lastError.code === dismissedCode) {
          mutateSession(dismissCurrentLastError);
        }
      },
    }
    : showAsyncRejectedBanner && latestAsyncRejected
      ? {
        text: roomErrorMessage(latestAsyncRejected.value, status.globalStopState),
        onDismiss: () => {
          mutateSession((s) => {
            s.dismissedRejectedSeq = latestAsyncRejected.seq;
            if (room.lastError && room.lastError.code === latestAsyncRejected.value) {
              dismissCurrentLastError(s);
            }
          });
        },
      }
      : showLastErrorBanner && room.lastError
        ? {
          text: roomErrorMessage(room.lastError.code, status.globalStopState),
          onDismiss: () => {
            mutateSession(dismissCurrentLastError);
          },
        }
        : null;

  const copyRoomCode = (code: string) => {
    if (!isValidRoomCode(code)) return;
    if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
      navigator.clipboard.writeText(code).then(() => {
        clearCopyTimer();
        setCopiedCode(true);
        copyTimerRef.current = window.setTimeout(() => {
          copyTimerRef.current = null;
          setCopiedCode(false);
        }, 1800);
      }).catch(() => undefined);
    }
  };

  const commitDuration = async (phase: RoomPhaseId, key: RoomPhaseName, rawSeconds: number) => {
    if (!isValidDuration(rawSeconds)) {
      setDurationError(roomErrorMessage("invalidDuration", status.globalStopState));
      return;
    }
    setDurationError(null);
    setDurationDrafts((prev) => {
      const next = { ...prev };
      delete next[key];
      return next;
    });
    if (rawSeconds === scheduleSeconds(room, key)) return;
    await runNormalAction(() => roomApi.setDuration(phase, rawSeconds));
  };

  const renderEventsDrawer = () => {
    const ordered = [...room.events].reverse();
    return (
      <Panel>
        <button
          type="button"
          className="room-events-toggle"
          data-testid="room-events-toggle"
          aria-expanded={eventsOpen}
          onClick={() => setEventsOpen((open) => !open)}
        >
          <span className="chevron"><Symbol name="chevron.right" size={10} weight="semibold" /></span>
          <span>{format("房间事件（%d）", room.events.length)}</span>
        </button>
        {eventsOpen ? (
          ordered.length === 0 ? (
            <div className="callout secondary">{t("暂无房间事件。")}</div>
          ) : (
            <div className="room-events-list" data-testid="room-events-list">
              {ordered.map((event) => (
                <div key={event.seq} className="room-event-row">
                  <span className="room-event-seq">#{event.seq}</span>
                  <span>{roomEventSummary(event, status.globalStopState)}</span>
                </div>
              ))}
            </div>
          )
        ) : null}
      </Panel>
    );
  };

  const renderConfirmDialog = () => {
    if (!activeConfirm) return null;
    if (activeConfirm.kind === "close") {
      return (
        <div className="room-confirm-backdrop" role="presentation" onClick={() => setConfirm(null)}>
          <div className="room-confirm" role="dialog" aria-modal="true" onClick={(e) => e.stopPropagation()}>
            <h2>{t("确认关闭房间？")}</h2>
            <p>{t("关闭后所有成员会立即失能并退出房间。")}</p>
            <div className="room-confirm-actions">
              <button type="button" className="btn" onClick={() => setConfirm(null)}>{t("取消")}</button>
              <button
                type="button"
                className="btn prominent-danger"
                data-testid="room-confirm-close"
                onClick={() => {
                  setConfirm(null);
                  runEscapeAction(() => roomApi.closeRoom());
                }}
              >
                {t("关闭房间")}
              </button>
            </div>
          </div>
        </div>
      );
    }
    if (activeConfirm.kind === "leaveActive") {
      return (
        <div className="room-confirm-backdrop" role="presentation" onClick={() => setConfirm(null)}>
          <div className="room-confirm" role="dialog" aria-modal="true" onClick={(e) => e.stopPropagation()}>
            <h2>{t("确认在比赛中离开房间？")}</h2>
            <p>{t("比赛中离开房间会当场失能本机并中止本轮联机练习。")}</p>
            <div className="room-confirm-actions">
              <button type="button" className="btn" onClick={() => setConfirm(null)}>{t("取消")}</button>
              <button
                type="button"
                className="btn prominent-danger"
                data-testid="room-confirm-leave"
                onClick={() => {
                  setConfirm(null);
                  runEscapeAction(() => roomApi.leave());
                }}
              >
                {t("确认离开")}
              </button>
            </div>
          </div>
        </div>
      );
    }
    const target = activeConfirm.member;
    return (
      <div className="room-confirm-backdrop" role="presentation" onClick={() => setConfirm(null)}>
        <div className="room-confirm" role="dialog" aria-modal="true" onClick={(e) => e.stopPropagation()}>
          <h2>{t("确认移出成员？")}</h2>
          <p>{format("将把 %@ 移出房间并作废其重连凭证；若在比赛中将当场失能。", target.name)}</p>
          <div className="room-confirm-actions">
            <button type="button" className="btn" onClick={() => setConfirm(null)}>{t("取消")}</button>
            <button
              type="button"
              className="btn prominent-danger"
              data-testid="room-confirm-kick"
              disabled={normalBusy || !inActiveRoomStage}
              onClick={() => {
                setConfirm(null);
                runNormalAction(() => roomApi.kickMember(target.id));
              }}
            >
              {t("确认移出")}
            </button>
          </div>
        </div>
      </div>
    );
  };

  const renderSharedAlerts = () => (
    <>
      {room.stage === "hostLost" ? (
        <div className="room-banner tone-warning" role="alert" data-testid="room-host-lost-banner">
          <span className="room-banner-icon"><Symbol name="wifi.exclamationmark" size={12} weight="medium" /></span>
          <div className="room-banner-body">
            <div className="room-banner-title">{t("房主已失联")}</div>
            <div className="room-banner-text">{t("本机已当场失能并清空准备状态，正留在房间等待房主恢复；重连后将保持失能与未准备状态。")}</div>
          </div>
          <div className="room-banner-actions">
            <button type="button" className="btn" data-testid="room-host-lost-leave" disabled={false} onClick={() => runEscapeAction(() => roomApi.leave())}>
              {t("离开房间")}
            </button>
          </div>
        </div>
      ) : null}

      {room.stage === "rejoining" && room.snapshot ? (
        <div className="room-banner tone-warning" role="alert" data-testid="room-rejoining-banner">
          <span className="room-banner-icon"><Symbol name="wifi.exclamationmark" size={12} weight="medium" /></span>
          <div className="room-banner-body">
            <div className="room-banner-title">{t("正在重新连接房间")}</div>
            <div className="room-banner-text">{t("与房主连接已中断，正在凭原身份尝试重连；期间本机保持失能与未准备状态，房间内容为断线前快照。")}</div>
          </div>
          <div className="room-banner-actions">
            <button type="button" className="btn" data-testid="room-rejoining-leave" disabled={false} onClick={() => runEscapeAction(() => roomApi.leave())}>
              {t("离开房间")}
            </button>
          </div>
        </div>
      ) : null}

      {room.role !== "none" && room.run.state === "aborted" ? (
        <div className="room-banner tone-danger" role="alert" data-testid="room-abort-banner">
          <span className="room-banner-icon"><Symbol name="exclamationmark.octagon.fill" size={14} weight="semibold" /></span>
          <div className="room-banner-body">
            <div className="room-banner-title">{t("本机局次已作废")}</div>
            <div className="room-banner-text" data-testid="room-abort-reason">
              {roomAbortReasonMessage(room.run.reason, room.run.refusal, status.globalStopState)}
            </div>
            <div className="room-banner-text">
              {room.controlsLocked
                ? t("控制权锁定至本轮房间比赛结束；回到大厅或重连后将保持失能、未准备，等待下一轮。")
                : t("本机已失能且未准备，可确认安全后等待下一轮。")}
            </div>
          </div>
        </div>
      ) : null}

      {showWithdrawnBanner && latestWithdrawn ? (
        <div className="room-banner tone-warning" role="alert" data-testid="room-ready-withdrawn-banner">
          <span className="room-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={11} weight="medium" /></span>
          <div className="room-banner-body">
            <div className="room-banner-title">{t("准备同意已收回")}</div>
            <div className="room-banner-text">{readyWithdrawnMessage(latestWithdrawn.value)}</div>
          </div>
          <div className="room-banner-actions">
            <button
              type="button"
              className="btn compact"
              data-testid="room-ready-withdrawn-dismiss"
              onClick={() => mutateSession((s) => { s.dismissedWithdrawnSeq = latestWithdrawn.seq; })}
            >
              {t("知道了")}
            </button>
          </div>
        </div>
      ) : null}

      {effectiveErrorBanner ? (
        <div className="room-banner tone-danger" role="alert" data-testid="room-error-banner">
          <span className="room-banner-icon"><Symbol name="exclamationmark.circle" size={12} /></span>
          <div className="room-banner-body">
            <div className="room-banner-title">{t("房间操作失败")}</div>
            <div className="room-banner-text">{effectiveErrorBanner.text}</div>
          </div>
          <div className="room-banner-actions">
            <button type="button" className="btn compact" data-testid="room-error-dismiss" onClick={effectiveErrorBanner.onDismiss}>{t("知道了")}</button>
          </div>
        </div>
      ) : null}
    </>
  );

  // ---- View 1: Connecting / Rejoining without snapshot ----
  if ((room.stage === "joining" || room.stage === "rejoining") && !room.snapshot) {
    return (
      <div className="room-page" data-testid="room-connecting-view">
        {renderSharedAlerts()}
        <Panel
          title={room.stage === "rejoining" ? t("正在重新连接房间…") : t("正在加入房间…")}
          subtitle={t("等待房主确认入房，期间本机保持失能。")}
        >
          <div className="room-meta-badges">
            {room.roomCode ? <span className="badge tone-accent mono">{t("房间码")} {room.roomCode}</span> : null}
            {room.hostAddress ? <span className="badge secondary mono">{room.hostAddress}:{room.port ?? 19795}</span> : null}
            <span className={`badge ${linkTone(room)}`}>{linkStatusText(room)}</span>
          </div>
          <div className="room-action-bar">
            <button type="button" className="btn" data-testid="room-cancel-join" disabled={false} onClick={() => runEscapeAction(() => roomApi.leave())}>
              <Symbol name="rectangle.portrait.and.arrow.right" size={12} weight="medium" />
              {t("取消并离开")}
            </button>
          </div>
        </Panel>
        {renderEventsDrawer()}
      </div>
    );
  }

  // ---- View 2: Entry (not in any room) ----
  if (room.role === "none") {
    return (
      <div className="room-page" data-testid="room-entry-view">
        {showEndedBanner && latestEnded ? (
          <div className="room-banner tone-warning" role="alert" data-testid="room-ended-banner">
            <span className="room-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={11} weight="medium" /></span>
            <div className="room-banner-body">
              <div className="room-banner-title">{t("房间状态提示")}</div>
              <div className="room-banner-text">{roomEndedMessage(latestEnded.value)}</div>
            </div>
            <div className="room-banner-actions">
              <button
                type="button"
                className="btn compact"
                data-testid="room-ended-dismiss"
                onClick={() => mutateSession((s) => { s.dismissedEndedSeq = latestEnded.seq; })}
              >
                {t("知道了")}
              </button>
            </div>
          </div>
        ) : null}

        {showJoinFailedBanner && latestJoinFailed ? (
          <div className="room-banner tone-danger" role="alert" data-testid="room-join-failed-banner">
            <span className="room-banner-icon"><Symbol name="exclamationmark.circle" size={12} /></span>
            <div className="room-banner-body">
              <div className="room-banner-title">{t("房间操作失败")}</div>
              <div className="room-banner-text">{roomErrorMessage(latestJoinFailed.value, status.globalStopState)}</div>
            </div>
            <div className="room-banner-actions">
              <button
                type="button"
                className="btn compact"
                data-testid="room-join-failed-dismiss"
                onClick={() => {
                  mutateSession((s) => {
                    s.dismissedJoinFailSeq = latestJoinFailed.seq;
                    if (
                      room.lastError &&
                      (room.lastError.operation === "join" || room.lastError.code === latestJoinFailed.value)
                    ) {
                      dismissCurrentLastError(s);
                    }
                  });
                }}
              >
                {t("知道了")}
              </button>
            </div>
          </div>
        ) : null}

        {renderSharedAlerts()}

        <Panel
          title={t("本机信息与比赛网卡")}
          subtitle={t("房间通信独立于机器人控制与 Radio 配置，不修改任何 Radio 参数（端口 19795）。")}
        >
          <div className="room-identity-row">
            <div className="room-field">
              <div className="room-field-head">
                <label className="callout w-medium" htmlFor="room-display-name">{t("本机显示名")}</label>
                <span className="grow" />
                <span className="footnote secondary tabular">{format("%d/32 字节", nameBytes)}</span>
              </div>
              <input
                id="room-display-name"
                className="text-field room-text-input"
                data-testid="room-display-name"
                value={displayName}
                placeholder={t("例如 Team 1234")}
                onChange={(e) => handleNameChange(e.target.value)}
              />
              {!nameValid ? (
                <div className="room-field-error" data-testid="room-name-error">
                  <Symbol name="exclamationmark.circle" size={12} />
                  <span>{roomErrorMessage("invalidName", status.globalStopState)}</span>
                </div>
              ) : null}
            </div>

            <div className="room-field">
              <div className="room-field-head">
                <label className="callout w-medium" htmlFor="room-interface-select">{t("比赛网卡")}</label>
                <span className="grow" />
                <button
                  type="button"
                  className="btn compact"
                  data-testid="room-refresh-interfaces"
                  onClick={() => { refreshInterfaces().catch(() => undefined); }}
                >
                  <Symbol name="arrow.clockwise" size={12} weight="medium" />
                  {t("刷新网卡")}
                </button>
              </div>
              <select
                id="room-interface-select"
                className="room-select"
                data-testid="room-interface-select"
                value={selectedInterface}
                onChange={(e) => setSelectedInterface(e.target.value)}
              >
                <option value="">{t("自动（按系统路由）")}</option>
                {interfaces.map((iface) => (
                  <option key={iface.name} value={iface.name}>
                    {iface.name} ({iface.address})
                  </option>
                ))}
              </select>
              {interfacesStatus === "loaded" && interfaces.length === 0 ? (
                <span className="footnote secondary" data-testid="room-interfaces-empty">{t("当前系统未枚举独立网卡，将自动按系统路由收发。")}</span>
              ) : null}
              {interfacesStatus === "error" ? (
                <div className="room-field-error" data-testid="room-interfaces-error">
                  <Symbol name="exclamationmark.circle" size={12} />
                  <span>{t("读取网卡列表失败，将暂用自动路由；可点击「刷新网卡」重试。")}</span>
                </div>
              ) : null}
            </div>
          </div>
        </Panel>

        <div className="room-columns">
          <Panel title={t("创建房间")} subtitle={t("由本机担任房主；房主同样可以驾驶本队机器人。")}>
            <p className="callout secondary" style={{ margin: 0 }}>
              {t("将生成 6 位数字房间码（保留前导零），其他 DS 可在局域网凭码发现或填本机 IP 加入。")}
            </p>
            <div className="room-action-bar">
              <button
                type="button"
                className="btn prominent-accent"
                data-testid="room-create-btn"
                disabled={normalBusy || !nameValid}
                onClick={() => runNormalAction(() => roomApi.hostCreate(displayName, selectedInterface || null))}
              >
                <Symbol name="plus" size={12} weight="medium" />
                {t("创建练习房间")}
              </button>
            </div>
          </Panel>

          <Panel title={t("加入房间")} subtitle={t("输入房主提供的 6 位数字房间码，搜索局域网或手填房主 IP。")}>
            <div className="room-field">
              <div className="room-field-head">
                <label className="callout w-medium" htmlFor="room-code-input">{t("6 位数字房间码")}</label>
                <span className="grow" />
                <span className="footnote secondary tabular">{format("已输入 %d/6 位", roomCodeInput.length)}</span>
              </div>
              <input
                id="room-code-input"
                type="text"
                inputMode="numeric"
                autoComplete="off"
                maxLength={6}
                className="text-field mono room-code-input"
                data-testid="room-code-input"
                value={roomCodeInput}
                placeholder={t("例如 001234")}
                onChange={(e) => setRoomCodeInput(sanitizeRoomCodeInput(e.target.value))}
                onKeyDown={(e) => {
                  if (e.key === "Enter" && !normalBusy && codeValid) {
                    if (canJoinWithCurrentInput) {
                      runNormalAction(() => roomApi.join(roomCodeInput, displayName, hostIpTrimmed || null, selectedInterface || null));
                    } else {
                      mutateSession((s) => { s.lastSearchedCode = roomCodeInput; });
                      runNormalAction(() => roomApi.discoveryStart(roomCodeInput));
                    }
                  }
                }}
              />
            </div>

            <div className="room-inline-row">
              <button
                type="button"
                className="btn"
                data-testid="room-discover-btn"
                disabled={normalBusy || !codeValid}
                onClick={() => {
                  mutateSession((s) => { s.lastSearchedCode = roomCodeInput; });
                  runNormalAction(() => roomApi.discoveryStart(roomCodeInput));
                }}
              >
                <Symbol name="magnifyingglass" size={12} weight="medium" />
                {t("搜索房间")}
              </button>
              {discovery?.running ? (
                <>
                  <button
                    type="button"
                    className="btn"
                    data-testid="room-discover-cancel-btn"
                    disabled={false}
                    onClick={() => runEscapeAction(() => roomApi.discoveryCancel())}
                  >
                    <Symbol name="xmark.circle" size={12} weight="medium" />
                    {t("停止搜索")}
                  </button>
                  <span className="badge tone-accent" data-testid="room-discovering-badge">{t("查房中…")}</span>
                </>
              ) : null}
            </div>

            {discoveryHits.length > 0 ? (
              <div className="room-discovery-box" data-testid="room-discovery-hits">
                <span className="fs11 w-semibold secondary">{t("已发现的房主")}</span>
                {discoveryHits.map((hit, idx) => (
                  <div key={`${hit.roomCode}-${hit.address}-${hit.port}-${idx}`} className="room-hit-row">
                    <div className="room-hit-info">
                      <span className="room-hit-name">{hit.hostName}</span>
                      <span className="room-hit-addr mono">
                        {hit.roomCode} · {hit.address}:{hit.port}
                      </span>
                    </div>
                    <button
                      type="button"
                      className="btn compact prominent-accent"
                      data-testid={`room-join-hit-${idx}`}
                      disabled={normalBusy || !nameValid}
                      onClick={() => {
                        const sameCodeHits = discoveryHits.filter((h) => h.roomCode === hit.roomCode);
                        const explicitIp = sameCodeHits.length > 1 ? hit.address : null;
                        runNormalAction(() => roomApi.join(hit.roomCode, displayName, explicitIp, selectedInterface || null));
                      }}
                    >
                      {t("加入此房间")}
                    </button>
                  </div>
                ))}
              </div>
            ) : null}

            {discoveryFinishedEmpty ? (
              <div className="room-refusal-row" data-testid="room-discovery-empty">
                <Symbol name="info.circle" size={11} weight="medium" />
                <span>
                  {codeValid
                    ? format("未在局域网找到房间码 %@（房间不存在、房主已关闭或比赛网卡不在同网段）。可重试搜索，或在下方手动填写房主 IP。", roomCodeInput)
                    : t("未在局域网找到该房间（房间不存在、房主已关闭或比赛网卡不在同网段）。可重试搜索，或在下方手动填写房主 IP。")}
                </span>
              </div>
            ) : null}

            <div className="room-field">
              <label className="callout w-medium" htmlFor="room-host-ip">{t("手动填写房主 IP（可选兜底）")}</label>
              <input
                id="room-host-ip"
                type="text"
                autoComplete="off"
                className="text-field mono room-text-input"
                data-testid="room-host-ip-input"
                value={hostIpInput}
                placeholder={t("例如 192.168.1.20（留空则用搜房结果）")}
                onChange={(e) => setHostIpInput(e.target.value)}
              />
              {!hostIpValid ? (
                <div className="room-field-error" data-testid="room-host-ip-error">
                  <Symbol name="exclamationmark.circle" size={12} />
                  <span>{roomErrorMessage("invalidAddress", status.globalStopState)}</span>
                </div>
              ) : null}
            </div>

            <div className="room-action-bar">
              <button
                type="button"
                className="btn prominent-accent"
                data-testid="room-join-btn"
                disabled={normalBusy || !canJoinWithCurrentInput}
                onClick={() =>
                  runNormalAction(() => roomApi.join(roomCodeInput, displayName, hostIpTrimmed || null, selectedInterface || null))
                }
              >
                <Symbol name="arrow.right.to.line" size={12} weight="medium" />
                {t("加入房间")}
              </button>
              {codeValid && nameValid && hostIpValid && !canJoinWithCurrentInput ? (
                <span className="footnote secondary">{t("请先搜索房间或填写房主 IPv4 地址。")}</span>
              ) : null}
            </div>
          </Panel>
        </div>

        {previewScenario ? (
          <PracticeRoomTopologyPreview
            initialScenario={previewScenario}
            onClose={() => setPreviewScenario(null)}
          />
        ) : (
          <Panel>
            <div className="room-preview-teaser">
              <div className="room-preview-teaser-copy">
                <div className="callout w-semibold">{t("新版可视化布局预览（模拟数据）")}</div>
                <div className="footnote secondary">
                  {t("查看未分配虚线圆圈、多系统图标、机器人外侧链路与三路通信的隔离演示；不影响真实联机、机器人连接或急停。")}
                </div>
              </div>
              <button
                type="button"
                className="btn"
                data-testid="room-topology-preview-open"
                onClick={() => setPreviewScenario("sixAllUnassigned")}
              >
                <Symbol name="person.3" size={12} />
                {t("打开模拟预览")}
              </button>
            </div>
          </Panel>
        )}

        {room.events.length > 0 ? renderEventsDrawer() : null}
      </div>
    );
  }

  // ---- In-Room views (Lobby / Armed / Running / Finished) ----
  const snapshot = room.snapshot;
  const isHost = room.role === "host";
  const roomCode = snapshot?.roomCode ?? room.roomCode ?? "------";
  const canCopyCode = isValidRoomCode(roomCode);

  const renderRoomHeader = () => (
    <Panel title={t("练习房间")}>
      <div className="room-header-bar">
        <div className="room-code-block">
          <span className="fs11 secondary">{t("房间码")}</span>
          <span className="room-code-digits" data-testid="room-code-display">{roomCode}</span>
        </div>

        <div className="room-meta-badges">
          <span className="badge tone-accent" data-testid="room-role-badge">
            <Symbol name={isHost ? "crown.fill" : "person.fill"} size={11} weight="medium" />
            {isHost ? t("房主") : t("参赛队员")}
          </span>
          <span className={`badge ${linkTone(room)}`} data-testid="room-link-badge">
            <Symbol name={room.stage === "hostLost" || room.stage === "rejoining" ? "wifi.exclamationmark" : "network"} size={11} weight="medium" />
            {linkStatusText(room)}
          </span>
          {liveTopology ? (
            <span className="badge secondary mono" data-testid="room-protocol-badge">
              {liveTopology.protocolVersion === "msrm-v2" ? t("MSRM v2 房间") : t("MSRM v1 房间")}
            </span>
          ) : null}
          {liveTopology?.isStale ? (
            <span className="badge tone-warning" data-testid="room-stale-badge">
              {t("快照已过期")}
            </span>
          ) : null}
          <span className="badge secondary mono" data-testid="room-binding-badge">
            {bindingLabel(room.binding)} · :{room.port ?? 19795}
          </span>
        </div>

        <div className="room-header-actions">
          <button
            type="button"
            className="btn"
            data-testid="room-copy-code"
            disabled={!canCopyCode}
            onClick={() => copyRoomCode(roomCode)}
          >
            <Symbol name="doc.on.doc" size={12} weight="medium" />
            {copiedCode ? t("已复制") : t("复制房间码")}
          </button>
          {isHost ? (
            <button
              type="button"
              className="btn danger-text"
              data-testid="room-close-btn"
              disabled={false}
              onClick={() => setConfirm({ kind: "close" })}
            >
              <Symbol name="rectangle.portrait.and.arrow.right" size={12} weight="medium" />
              {t("关闭房间")}
            </button>
          ) : (
            <button
              type="button"
              className="btn"
              data-testid="room-leave-btn"
              disabled={false}
              onClick={() => {
                if (inActiveRoomStage && (room.run.state === "armed" || room.run.state === "running")) {
                  setConfirm({ kind: "leaveActive" });
                } else {
                  runEscapeAction(() => roomApi.leave());
                }
              }}
            >
              <Symbol name="rectangle.portrait.and.arrow.right" size={12} weight="medium" />
              {t("离开房间")}
            </button>
          )}
        </div>
      </div>
    </Panel>
  );

  if (!snapshot) {
    return (
      <div className="room-page" data-testid="room-waiting-snapshot">
        {renderSharedAlerts()}
        {renderRoomHeader()}
        <Panel>
          <div className="callout secondary">{t("等待同步房间状态…")}</div>
        </Panel>
        {renderEventsDrawer()}
        {renderConfirmDialog()}
      </div>
    );
  }

  const snapshotKind = snapshot.state.kind;

  // ---- View 3: Lobby ----
  if (snapshotKind === "lobby") {
    const localConfirmedReady = Boolean(room.local?.isReady) && room.ready.consent && inActiveRoomStage;
    const readyPendingAck = !localConfirmedReady && room.ready.consent && inActiveRoomStage;
    const readyMembers = snapshot.members.filter((m) => (isLocalMember(m, room) ? localConfirmedReady : m.isReady));
    const nonHostMembers = snapshot.members.filter((m) => !m.isHost && m.id !== 1);
    const totalScheduleSeconds =
      snapshot.schedule.autoSeconds + snapshot.schedule.transitionSeconds + snapshot.schedule.teleopSeconds;

    return (
      <div className="room-page" data-testid="room-lobby-view">
        {renderSharedAlerts()}
        {renderRoomHeader()}

        <Panel
          title={t("本机准备与同步开赛")}
          subtitle={t("房主只下发共同时间表与统一开赛时刻，是否使能完全由本机安全门裁决。")}
        >
          <div className="room-local-strip">
            {room.local ? (
              <div className="room-local-summary">
                <span className="room-local-name">{room.local.name}</span>
                <span className="badge tone-accent">{t("本机")}</span>
                {(() => {
                  const localNode = liveTopology?.members.find((m) => m.isLocal);
                  const localStation = localNode ? localNode.station : room.local.station;
                  const alliance = stationAlliance(localStation);
                  return (
                    <span
                      className={`badge ${alliance ? `alliance-${alliance}` : "secondary"}`}
                      data-testid="room-local-station"
                    >
                      <Symbol name="flag.fill" size={11} weight="medium" />
                      {stationLabel(localStation)}
                    </span>
                  );
                })()}
                <span
                  className={`badge ${localConfirmedReady ? "tone-success" : "secondary"}`}
                  data-testid="room-local-ready-badge"
                >
                  <Symbol name={localConfirmedReady ? "checkmark.circle.fill" : "circle"} size={11} weight="medium" />
                  {localConfirmedReady ? t("已准备") : t("未准备")}
                </span>
                {readyPendingAck ? (
                  <span className="badge tone-warning" data-testid="room-ready-pending-badge">{t("等待房主确认准备…")}</span>
                ) : null}
              </div>
            ) : null}

            <div className="room-action-bar">
              {localConfirmedReady || readyPendingAck ? (
                <button
                  type="button"
                  className="btn"
                  data-testid="room-ready-btn"
                  disabled={false}
                  onClick={() => runEscapeAction(() => roomApi.setReady(false))}
                >
                  <Symbol name="xmark.circle" size={12} weight="medium" />
                  {t("取消准备")}
                </button>
              ) : (
                <button
                  type="button"
                  className="btn prominent-success"
                  data-testid="room-ready-btn"
                  disabled={normalBusy || !inActiveRoomStage || !room.ready.canReady}
                  title={
                    inActiveRoomStage && room.ready.canReady
                      ? t("准备就绪")
                      : roomErrorMessage(room.ready.refusal ?? "hostLost", status.globalStopState)
                  }
                  onClick={() => runNormalAction(() => roomApi.setReady(true))}
                >
                  <Symbol name="checkmark.circle" size={12} weight="medium" />
                  {t("准备就绪")}
                </button>
              )}

              {isHost ? (
                <button
                  type="button"
                  className="btn prominent-accent"
                  data-testid="room-start-btn"
                  disabled={normalBusy || !inActiveRoomStage || !room.start?.canStart}
                  title={
                    inActiveRoomStage && room.start?.canStart
                      ? t("开始比赛")
                      : roomErrorMessage(room.start?.refusal, status.globalStopState)
                  }
                  onClick={() => runNormalAction(() => roomApi.startMatch())}
                >
                  <Symbol name="flag.checkered" size={12} weight="medium" />
                  {t("开始比赛")}
                </button>
              ) : localConfirmedReady ? (
                <span className="callout secondary" data-testid="room-waiting-host-start">{t("等待房主发起同步开赛")}</span>
              ) : null}
            </div>

            {!room.ready.consent && !room.ready.canReady && room.ready.refusal ? (
              <div className="room-refusal-row" data-testid="room-ready-refusal">
                <Symbol name="exclamationmark.triangle.fill" size={11} weight="medium" />
                <span>{roomErrorMessage(room.ready.refusal, status.globalStopState)}</span>
                {room.ready.refusal === "globalStopUnavailable" && onNavigate ? (
                  <button type="button" className="btn compact" data-testid="room-open-permissions" onClick={() => onNavigate("permissions")}>
                    {t("权限与帮助")}
                  </button>
                ) : null}
                {room.ready.refusal === "notConnected" && onNavigate ? (
                  <button type="button" className="btn compact" data-testid="room-open-setup" onClick={() => onNavigate("setup")}>
                    {t("连接")}
                  </button>
                ) : null}
              </div>
            ) : null}

            {isHost && !room.start?.canStart && room.start?.refusal ? (
              <div className="footnote secondary" data-testid="room-start-refusal">
                {roomErrorMessage(room.start.refusal, status.globalStopState)}
              </div>
            ) : null}

            {isHost ? (
              <div className="footnote secondary" data-testid="room-ready-summary">
                {readyMembers.length === 0
                  ? t("还没有 DS 准备就绪")
                  : `${format("本轮已准备：%d 台 DS", readyMembers.length)} · ${readyMembers.map((m) => m.name).join(", ")}`}
              </div>
            ) : null}
          </div>
        </Panel>

        {liveTopology ? (
          <Panel
            title={t("房间拓扑与联盟站位")}
            subtitle={t("直观展示当前房间成员、联盟分配与实际连接状态；未接入协议的远端机器人与多路细节按未知/实况显示。")}
          >
            <PracticeRoomTopology
              model={liveTopology}
              busy={normalBusy}
              onAssignStation={(memberId, station) => {
                if (station === null && !liveTopology.canUnassignStations) return;
                runNormalAction(() => roomApi.assignStation(memberId, station));
              }}
              onRequestKick={(member) => setConfirm({ kind: "kick", member })}
            />
          </Panel>
        ) : null}

        <Panel
          title={t("成员与站位")}
          subtitle={t("房主可在大厅分配站位或移出成员；其他成员只读。离线成员会短暂保留席位等待重连。")}
        >
          <div className="room-member-list" data-testid="room-member-list">
            {snapshot.members.map((member) => {
              const local = isLocalMember(member, room);
              const memberReady = local ? localConfirmedReady : member.isReady;
              const topoNode = liveTopology?.members.find((m) => m.id === member.id);
              const effectiveStation = topoNode ? topoNode.station : member.station;
              const alliance = stationAlliance(effectiveStation);
              const allowUnassign = Boolean(liveTopology?.canUnassignStations);
              return (
                <div key={member.id} className="room-member-row" data-testid={`room-member-${member.id}`}>
                  <div className="room-member-identity">
                    <span className="room-member-name">{member.name}</span>
                    {member.isHost ? (
                      <span className="badge tone-accent">
                        <Symbol name="crown.fill" size={11} weight="medium" />
                        {t("房主")}
                      </span>
                    ) : null}
                    {local ? <span className="badge tone-accent">{t("本机")}</span> : null}
                    {!member.isConnected ? (
                      <span className="badge tone-warning" data-testid={`member-offline-${member.id}`}>
                        <Symbol name="wifi.exclamationmark" size={12} weight="medium" />
                        {t("已失联（保留席位）")}
                      </span>
                    ) : null}
                  </div>

                  <div className="room-member-controls">
                    {isHost ? (
                      <div className="room-station-picker">
                        {alliance ? <span className={`station-dot ${alliance}`} aria-hidden="true" /> : null}
                        <select
                          className="room-select"
                          aria-label={format("%@ 联盟站位", member.name)}
                          data-testid={`station-select-${member.id}`}
                          value={effectiveStation === null ? "unassigned" : String(effectiveStation)}
                          disabled={normalBusy || !inActiveRoomStage}
                          onChange={(e) => {
                            const val = e.target.value;
                            if (val === "unassigned") {
                              if (!allowUnassign) return;
                              runNormalAction(() => roomApi.assignStation(member.id, null));
                            } else {
                              runNormalAction(() => roomApi.assignStation(member.id, Number(val)));
                            }
                          }}
                        >
                          {allowUnassign || effectiveStation === null ? (
                            <option value="unassigned" disabled={!allowUnassign}>
                              {t("未分配")}
                            </option>
                          ) : null}
                          {ROOM_STATIONS.map((station) => {
                            const owner = snapshot.members.find((other) => {
                              if (other.id === member.id) return false;
                              const otherNode = liveTopology?.members.find((m) => m.id === other.id);
                              const otherStation = otherNode ? otherNode.station : other.station;
                              return otherStation === station;
                            });
                            return (
                              <option key={station} value={String(station)} disabled={Boolean(owner)}>
                                {owner
                                  ? format("%@ · 已由 %@ 使用", stationLabel(station), owner.name)
                                  : stationLabel(station)}
                              </option>
                            );
                          })}
                        </select>
                      </div>
                    ) : (
                      <span className={`badge ${alliance ? `alliance-${alliance}` : "secondary"}`} data-testid={`member-station-${member.id}`}>
                        {alliance ? <span className={`station-dot ${alliance}`} aria-hidden="true" /> : null}
                        {stationLabel(effectiveStation)}
                      </span>
                    )}

                    <span
                      className={`badge ${memberReady ? "tone-success" : "secondary"}`}
                      data-testid={`member-ready-${member.id}`}
                    >
                      <Symbol name={memberReady ? "checkmark.circle.fill" : "circle"} size={11} weight="medium" />
                      {memberReady ? t("已准备") : t("未准备")}
                    </span>

                    {isHost && !member.isHost && member.id !== 1 ? (
                      <button
                        type="button"
                        className="btn compact danger-text"
                        data-testid={`kick-member-${member.id}`}
                        aria-label={format("移出成员 %@", member.name)}
                        disabled={normalBusy || !inActiveRoomStage}
                        onClick={() => setConfirm({ kind: "kick", member: { id: member.id, name: member.name } })}
                      >
                        <Symbol name="person.badge.minus" size={12} weight="medium" />
                        {t("移出")}
                      </button>
                    ) : null}
                  </div>
                </div>
              );
            })}
          </div>
        </Panel>

        <div className={isHost ? "room-columns" : undefined}>
          <Panel
            title={t("共同比赛时间表")}
            subtitle={t("全房间共用同一组时长（1–999 秒）；获授权成员可修改对应阶段。")}
            trailing={<span className="badge secondary tabular">{format("总时长 %@", formatRoomClock(totalScheduleSeconds))}</span>}
          >
            <div className="room-schedule-list">
              {ROOM_PHASES.map((phase) => {
                const editable = inActiveRoomStage && Boolean(room.edit[phase.key]);
                const authoritative = scheduleSeconds(room, phase.key);
                const draft = durationDrafts[phase.key];
                const shown = draft ?? String(authoritative);
                return (
                  <div key={phase.key} className="room-schedule-row" data-testid={`schedule-row-${phase.key}`}>
                    <span className="room-schedule-phase">{t(phase.label)}</span>
                    {editable ? (
                      <div className="room-stepper">
                        <button
                          type="button"
                          className="btn room-stepper-btn"
                          data-testid={`duration-dec-${phase.key}`}
                          aria-label={format("减少%@时长", t(phase.label))}
                          disabled={normalBusy || authoritative <= 1}
                          onClick={() => commitDuration(phase.id, phase.key, Math.max(1, authoritative - 1))}
                        >
                          −
                        </button>
                        <input
                          type="text"
                          inputMode="numeric"
                          className="text-field mono room-seconds-input"
                          data-testid={`duration-input-${phase.key}`}
                          aria-label={format("%@时长（秒）", t(phase.label))}
                          value={shown}
                          disabled={normalBusy}
                          onChange={(e) => {
                            const digits = e.target.value.replace(/[^0-9]/g, "").slice(0, 3);
                            setDurationDrafts((prev) => ({ ...prev, [phase.key]: digits }));
                          }}
                          onBlur={() => {
                            if (draft === undefined) return;
                            const parsed = Number(draft);
                            if (draft === "" || !isValidDuration(parsed)) {
                              setDurationError(roomErrorMessage("invalidDuration", status.globalStopState));
                              setDurationDrafts((prev) => {
                                const next = { ...prev };
                                delete next[phase.key];
                                return next;
                              });
                              return;
                            }
                            commitDuration(phase.id, phase.key, parsed);
                          }}
                          onKeyDown={(e) => {
                            if (e.key === "Enter") {
                              const parsed = Number(shown);
                              commitDuration(phase.id, phase.key, parsed);
                            } else if (e.key === "Escape") {
                              setDurationError(null);
                              setDurationDrafts((prev) => {
                                const next = { ...prev };
                                delete next[phase.key];
                                return next;
                              });
                            }
                          }}
                        />
                        <button
                          type="button"
                          className="btn room-stepper-btn"
                          data-testid={`duration-inc-${phase.key}`}
                          aria-label={format("增加%@时长", t(phase.label))}
                          disabled={normalBusy || authoritative >= 999}
                          onClick={() => commitDuration(phase.id, phase.key, Math.min(999, authoritative + 1))}
                        >
                          +
                        </button>
                        <span className="footnote secondary">{t("秒")}</span>
                      </div>
                    ) : (
                      <div className="room-inline-row">
                        <span className="callout w-medium tabular" data-testid={`duration-readonly-${phase.key}`}>
                          {authoritative} {t("秒")}
                        </span>
                        <span className="badge secondary">{t("只读")}</span>
                      </div>
                    )}
                  </div>
                );
              })}
              {durationError ? (
                <div className="room-field-error">
                  <Symbol name="exclamationmark.circle" size={12} />
                  <span>{durationError}</span>
                </div>
              ) : null}
            </div>
          </Panel>

          {isHost ? (
            <Panel
              title={t("按成员授权")}
              subtitle={t("仅房主可按成员与阶段授予或撤销时长编辑权。")}
            >
              {nonHostMembers.length === 0 ? (
                <div className="callout secondary" data-testid="room-grants-empty">{t("房间中还没有其他成员。")}</div>
              ) : (
                <div className="room-grant-table" data-testid="room-grants-table">
                  <div className="room-grant-header">
                    <span>{t("成员")}</span>
                    {ROOM_PHASES.map((phase) => (
                      <span
                        key={phase.key}
                        className="room-grant-cell"
                        data-testid={`room-grant-header-${phase.key}`}
                      >
                        {grantPhaseHeader(phase.key)}
                      </span>
                    ))}
                  </div>
                  {nonHostMembers.map((member) => (
                    <div key={member.id} className="room-grant-row">
                      <span className="callout w-medium">{member.name}</span>
                      {ROOM_PHASES.map((phase) => {
                        const checked = member.editGrants.includes(phase.key);
                        return (
                          <div key={phase.key} className="room-grant-cell">
                            <input
                              type="checkbox"
                              className="room-checkbox"
                              data-testid={`grant-${member.id}-${phase.key}`}
                              aria-label={format("允许 %@ 修改%@", member.name, t(phase.label))}
                              checked={checked}
                              disabled={normalBusy || !inActiveRoomStage}
                              onChange={(e) => runNormalAction(() => roomApi.setEditGrant(member.id, phase.id, e.target.checked))}
                            />
                          </div>
                        );
                      })}
                    </div>
                  ))}
                </div>
              )}
            </Panel>
          ) : null}
        </div>

        {renderEventsDrawer()}
        {renderConfirmDialog()}
      </div>
    );
  }

  // ---- View 4: Match Active (Armed / Running / Finished) ----
  const participants = snapshot.state.participants ?? [];
  const totalSec = snapshot.schedule.autoSeconds + snapshot.schedule.transitionSeconds + snapshot.schedule.teleopSeconds;
  const elapsedSec =
    room.run.state === "running" && typeof room.run.remaining === "number"
      ? Math.max(0, Math.min(totalSec, totalSec - room.run.remaining))
      : snapshotKind === "finished"
        ? totalSec
        : 0;
  const progressFraction = totalSec > 0 ? elapsedSec / totalSec : 0;

  const stageTitle =
    snapshotKind === "armed"
      ? t("同步开赛倒数")
      : snapshotKind === "running"
        ? t("比赛进行中")
        : t("本轮已结束");

  const matchBadgeText = snapshot.state.matchID ? format("第 #%d 局", snapshot.state.matchID) : "";

  const renderArmedHero = () => (
    <div className="room-armed-hero">
      <div>
        <div className="callout w-semibold">{t("距离统一开赛")}</div>
        <div className="footnote secondary">{t("本机已武装，到达开赛时刻前将再次检查本机安全门。")}</div>
      </div>
      <div className="room-armed-clock" data-testid="room-armed-countdown">
        {formatTenths(room.run.startIn)}
      </div>
    </div>
  );

  const renderRunningMetrics = () => (
    <>
      <div className="room-metrics">
        <div className="room-metric-card">
          <span className="room-metric-label">
            <Symbol name="flag.fill" size={11} weight="medium" />
            {t("当前阶段")}
          </span>
          <span className="room-metric-value accent" data-testid="room-run-phase">
            {phaseLabel(room.run.phase)}
          </span>
        </div>
        <div className="room-metric-card">
          <span className="room-metric-label">
            <Symbol name="timer" size={14} />
            {t("本阶段剩余")}
          </span>
          <span className="room-metric-value" data-testid="room-phase-remaining">
            {formatTenths(room.run.phaseRemaining)}
          </span>
        </div>
        <div className="room-metric-card">
          <span className="room-metric-label">
            <Symbol name="person.3" size={12} />
            {t("本局剩余")}
          </span>
          <span className="room-metric-value" data-testid="room-total-remaining">
            {formatRoomClock(room.run.remaining)}
          </span>
        </div>
      </div>

      <div className="room-phase-track" aria-hidden="true">
        <div
          className={`room-phase-seg auto${room.run.phase === "auto" ? "" : " inactive"}`}
          style={{ flexGrow: snapshot.schedule.autoSeconds }}
        />
        <div
          className={`room-phase-seg transition${room.run.phase === "transition" ? "" : " inactive"}`}
          style={{ flexGrow: snapshot.schedule.transitionSeconds }}
        />
        <div
          className={`room-phase-seg teleop${room.run.phase === "teleop" ? "" : " inactive"}`}
          style={{ flexGrow: snapshot.schedule.teleopSeconds }}
        />
      </div>
      <div
        className="room-progress-bar"
        role="progressbar"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.round(progressFraction * 100)}
      >
        <div className="room-progress-fill" style={{ width: `${progressFraction * 100}%` }} />
      </div>
    </>
  );

  const renderLocalStopHint = () => (
    <div className="footnote secondary" data-testid="room-local-stop-hint">
      {derived.showShortcutHints
        ? t("本机停机随时优先：按 Return 失能，按 Space 急停，自动阶段按 Backspace 停机。")
        : t("本机停机随时优先：全局停机监听未就绪，请使用底部按钮失能或急停。")}
    </div>
  );

  const renderActiveMatchBody = () => {
    if (room.run.state === "running") return renderRunningMetrics();
    if (room.run.state === "armed") return renderArmedHero();
    if (room.run.state === "idle") {
      return (
        <div className="room-refusal-row" data-testid="room-spectator-notice">
          <Symbol name="info.circle" size={11} weight="medium" />
          <span>{t("本机未参与本轮（全程零使能）")} — {t("等待本轮比赛结束并返回大厅后，可参与下一轮。")}</span>
        </div>
      );
    }
    if (room.run.state === "aborted") {
      return (
        <div className="room-refusal-row" data-testid="room-aborted-waiting-notice">
          <Symbol name="info.circle" size={11} weight="medium" />
          <span>{t("本机已中止本轮（保持失能），正等待房间内其他成员结束本局。")}</span>
        </div>
      );
    }
    return (
      <div className="room-refusal-row" data-testid="room-state-syncing">
        <Symbol name="info.circle" size={11} weight="medium" />
        <span>
          {snapshotKind === "running"
            ? t("本机比赛计时已结束（已失能），正在等待房主同步结算…")
            : t("正在同步房间阶段状态…")}
        </span>
      </div>
    );
  };

  return (
    <div className="room-page" data-testid={`room-match-${snapshotKind}-view`}>
      {renderSharedAlerts()}
      {renderRoomHeader()}

      <Panel
        title={stageTitle}
        trailing={matchBadgeText ? <span className="badge tone-accent tabular">{matchBadgeText}</span> : undefined}
      >
        {snapshotKind === "armed" || snapshotKind === "running" ? (
          <>
            {renderActiveMatchBody()}
            {renderLocalStopHint()}
          </>
        ) : null}

        {snapshotKind === "finished" ? (
          <div className="room-local-strip" data-testid="room-finished-summary">
            <div className="callout w-semibold">
              {snapshot.state.endReason === "abortedByHost"
                ? t("房主已中止本轮比赛。")
                : t("本轮联机练习已正常完成。")}
            </div>
            <div className="callout secondary">
              {t("所有参赛 DS 已失能并清空准备状态，等待返回大厅开始下一轮。")}
            </div>
          </div>
        ) : null}

        <div className="room-action-bar">
          {isHost && room.start?.canAbort ? (
            <button
              type="button"
              className="btn prominent-danger"
              data-testid="room-abort-btn"
              disabled={false}
              onClick={() => runEscapeAction(() => roomApi.abortMatch())}
            >
              <Symbol name="stop.fill" size={12} weight="medium" />
              {t("中止本局")}
            </button>
          ) : null}

          {isHost && room.start?.canReturnToLobby ? (
            <button
              type="button"
              className="btn prominent-accent"
              data-testid="room-return-lobby-btn"
              disabled={normalBusy || !inActiveRoomStage}
              onClick={() => runNormalAction(() => roomApi.returnToLobby())}
            >
              <Symbol name="arrow.uturn.backward" size={12} weight="medium" />
              {t("返回大厅")}
            </button>
          ) : null}

          {!isHost && snapshotKind === "finished" ? (
            <span className="callout secondary" data-testid="room-waiting-return">{t("等待房主返回大厅…")}</span>
          ) : null}
        </div>
      </Panel>

      {liveTopology ? (
        <Panel
          title={t("房间拓扑与联盟站位")}
          subtitle={t("直观展示当前房间成员、联盟分配与实际连接状态；未接入协议的远端机器人与多路细节按未知/实况显示。")}
        >
          <PracticeRoomTopology
            model={liveTopology}
            busy={normalBusy}
            onRequestKick={(member) => setConfirm({ kind: "kick", member })}
          />
        </Panel>
      ) : null}

      <Panel title={t("参赛名单")}>
        {participants.length === 0 ? (
          <div className="callout secondary">{t("本轮无参赛记录。")}</div>
        ) : (
          <div className="room-member-list" data-testid="room-participants-list">
            {participants.map((p) => {
              const memberInfo = snapshot.members.find((m) => m.id === p.id);
              const alliance = stationAlliance(p.station);
              const local = room.role === "host" ? p.id === 1 : room.memberID === p.id;
              return (
                <div key={p.id} className="room-member-row" data-testid={`room-participant-${p.id}`}>
                  <div className="room-member-identity">
                    <span className="room-member-name">{p.name}</span>
                    {p.id === 1 || memberInfo?.isHost ? (
                      <span className="badge tone-accent">
                        <Symbol name="crown.fill" size={11} weight="medium" />
                        {t("房主")}
                      </span>
                    ) : null}
                    {local ? <span className="badge tone-accent">{t("本机")}</span> : null}
                    {memberInfo && !memberInfo.isConnected ? (
                      <span className="badge tone-warning">
                        <Symbol name="wifi.exclamationmark" size={12} weight="medium" />
                        {t("已失联（保留席位）")}
                      </span>
                    ) : null}
                  </div>
                  <div className="room-member-controls">
                    <span className={`badge alliance-${alliance}`}>
                      <span className={`station-dot ${alliance}`} aria-hidden="true" />
                      {stationLabel(p.station)}
                    </span>
                    {isHost && p.id !== 1 && memberInfo ? (
                      <button
                        type="button"
                        className="btn compact danger-text"
                        data-testid={`kick-member-${p.id}`}
                        aria-label={format("移出成员 %@", p.name)}
                        disabled={normalBusy || !inActiveRoomStage}
                        onClick={() => setConfirm({ kind: "kick", member: { id: p.id, name: p.name } })}
                      >
                        <Symbol name="person.badge.minus" size={12} weight="medium" />
                        {t("移出")}
                      </button>
                    ) : null}
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </Panel>

      {renderEventsDrawer()}
      {renderConfirmDialog()}
    </div>
  );
}
