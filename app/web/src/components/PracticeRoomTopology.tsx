// Independent Multiplayer Practice Room Topology Visualizer (Red Book §2.5).
// Pure presentation + controlled callbacks: never mutates real room or robot safety state directly.

import { useEffect, useMemo, useRef, useState } from "react";
import { format, registerContextualTranslations, registerTranslations, t } from "../i18n";
import { ROOM_STATIONS, stationLabel } from "../room";
import {
  classifyEmergencyDisplay,
  computeRoomTopologyLayout,
  isMemberRemoteEvidenceStale,
  summarizeRoomTopologySafety,
  type ComputerPlatform,
  type EmergencyDisplayKind,
  type PeerTransportKind,
  type PeerTransportStatus,
  type RobotConnectionState,
  type RobotLinkMedium,
  type RoomTopologyModel,
  type TopologyComputerNode,
  type TopologyPeerLink,
} from "../roomTopology";
import type { RoomEvidenceSource, RoomPresenceState } from "../room";
import "./PracticeRoomTopology.css";

registerContextualTranslations("topology-card", {
  "本机": "Local",
});

registerTranslations({
  // Zones & topology headers
  "未分配区域": "Unassigned",
  "全部已分配": "All Assigned",
  "红方联盟": "Red Alliance",
  "蓝方联盟": "Blue Alliance",
  "空位": "Open",
  "点击放入": "Assign here",
  "移回未分配": "Unassign",
  "模拟": "Sim",
  "房间在线": "Room Online",
  "房间离线": "Room Offline",
  "在线状态未知": "Presence Unknown",
  "数据已过期": "Stale Data",
  "仅房主可分配站位；点击电脑节点可查看设备、机器人与链路明细。":
    "Only the host can assign stations. Click any computer to inspect device, robot, and link details.",
  "点击任意电脑选中，再点击空的红/蓝站位分配，或点击已分配电脑取消站位。":
    "Click a computer to select it, then click an empty Red/Blue slot to assign or unassign.",
  "已选中 %@ — 点击空的红/蓝站位分配": "Selected %@ — click an empty Red/Blue slot to assign",
  "已选中 %@ — 点击空的红/蓝站位分配，或点击虚线圆圈取消站位":
    "Selected %@ — click an empty Red/Blue slot to assign, or click the dashed circle to unassign",
  "取消选中": "Clear Selection",

  // OS names
  "未知系统": "Unknown OS",

  // E-Stop 4-way distinction (never claim unconfirmed "All Stopped")
  "急停状态": "E-Stop Status",
  "本机已锁存急停": "Local E-Stop Latched",
  "已收到远端急停锁存报告": "Remote E-Stop Latch Reported",
  "最后已知急停锁存状态已过期": "Last-Known E-Stop Latch Expired",
  "最后已知急停状态已过期": "Last-Known E-Stop State Expired",
  "对端急停状态未知": "Peer E-Stop Unknown",
  "未锁存": "Not Latched",
  "仅反映各节点直接观测或最新有效报告，不代表未回报节点已停止。":
    "Reflects direct local observation and fresh reports only; unreported or stale peers are not confirmed stopped.",
  "急停锁存与状态新鲜度提示": "E-Stop Latch & Freshness Notice",
  "房间急停已触发": "Room E-Stop Active",
  "触发来源：%@ (#%d)": "Origin: %@ (#%d)",
  "本机已锁存：%@": "Local latched: %@",
  "已收到远端锁存报告：%@": "Remote latch reported: %@",
  "最后已知状态已过期：%@": "Last-known state expired: %@",
  "最后已知急停已锁存（已过期）：%@": "Last-known E-Stop latched (expired): %@",
  "远端报告已过期：%@": "Stale remote evidence: %@",
  "远端报告已过期": "Stale Remote Evidence",
  "机器人报告已过期": "Robot Report Stale",
  "对端状态未知：%@": "Peer status unknown: %@",
  "房主状态已过期，远端在线/机器人/急停状态均已降级为未知。":
    "Host state has expired; remote presence, robot, and E-Stop states are degraded to unknown.",
  "失联或超期成员的机器人/急停报告已过期并降级为未知，不代表该节点已停止或安全。":
    "Robot and E-Stop reports for disconnected or aged peers have expired and degraded to unknown; they are not confirmed stopped or safe.",
  "（已过期）": " (Stale)",
  "急停": "E-STOP",
  "过期": "Stale",
  "协议冲突": "Protocol Conflict",
  "事件 #%@": "Incident #%@",
  "触发成员 #%d": "Origin #%d",
  "最后已知：已锁存": "Last known: Latched",
  "最后已知：未锁存": "Last known: Not Latched",

  // Identity & Evidence
  "设备身份与数据来源": "Device Identity & Data Source",
  "设备 ID 未知": "Device ID Unknown",
  "本机直采": "Local Direct",
  "实时心跳": "Fresh Heartbeat",
  "房主上报": "Host Report",
  "状态已过期": "Expired Report",
  "无底层证据": "No Evidence",
  "模拟数据": "Simulated",
  "v1 桥接": "v1 Bridge",
  "v2 权威视图": "v2 Authority",
  "实时不可用": "Unavailable",

  // Robot link states & mediums
  "机器人连接": "Robot Link",
  "未连接": "Disconnected",
  "连接中": "Connecting",
  "正常连接": "Connected",
  "连接中断": "Interrupted",
  "未知": "Unknown",
  "以太网": "Ethernet",
  "Wi-Fi": "Wi-Fi",
  "蓝牙": "Bluetooth",
  "局域网": "LAN",
  "无链路": "No Link",
  "切换机器人模拟状态": "Cycle Simulated Robot State",

  // Peer links
  "电脑间通信链路": "Peer Room Links",
  "当前无其他电脑连接": "No peer links yet",
  "正常": "Active",
  "波动/重连中": "Degraded",
  "已中断": "Dropped",
  "已断开": "Disconnected",
  "未分配": "Unassigned",
  "点击链路胶囊可切换模拟通断": "Click transport chips to toggle simulated link drops",

  // Inspector & legend
  "系统与身份": "Platform & Role",
  "站位操作": "Station Assignment",
  "成员状态": "Member Status",
  "机器人": "Robot",
  "三路 / 多路房间链路": "Multi-Link Room Transport",
  "房间在线不等同于机器人已连接": "Room online does not mean robot connected",
  "%@ 的机器人（%@）": "%@'s robot (%@)",
  "点击将 %@ 分配至 %@": "Assign %@ to %@",
  "点击将 %@ 移回未分配圆圈": "Move %@ back to unassigned circle",
});

// ============================================================================
// Crisp macOS-style Monochrome Vector Icons (inline SVG, currentColor, 0 external deps)
// ============================================================================

export function PlatformIcon({ platform, size = 14 }: { platform: ComputerPlatform; size?: number }) {
  switch (platform) {
    case "macOS":
      // macOS Finder-inspired rounded display face (instantly recognizable, monochrome SF weight)
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="2" y="2" width="12" height="12" rx="3" stroke="currentColor" strokeWidth="1.4" />
          <path d="M8.3 2.4 C7.1 5.6 7.1 8.4 8.2 9.2 H9.5 C8.5 10.6 8.3 12 8.6 13.6" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" strokeLinejoin="round" />
          <circle cx="5.4" cy="6.1" r="0.85" fill="currentColor" />
          <circle cx="10.7" cy="6.1" r="0.85" fill="currentColor" />
          <path d="M5.1 10.3 C6.6 11.7 9.4 11.7 10.9 10.3" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
        </svg>
      );
    case "windows10":
      // Windows 10 angled 4-pane perspective flag
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
          <path d="M2 4.2 L7.2 3.4 V7.6 H2 V4.2 Z M8.1 3.3 L14 2.3 V7.6 H8.1 V3.3 Z M2 8.4 H7.2 V12.6 L2 11.8 V8.4 Z M8.1 8.4 H14 V13.7 L8.1 12.7 V8.4 Z" />
        </svg>
      );
    case "windows11":
      // Windows 11 flat symmetrical 2x2 square tiles
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
          <rect x="2.2" y="2.2" width="5.2" height="5.2" rx="0.8" />
          <rect x="8.6" y="2.2" width="5.2" height="5.2" rx="0.8" />
          <rect x="2.2" y="8.6" width="5.2" height="5.2" rx="0.8" />
          <rect x="8.6" y="8.6" width="5.2" height="5.2" rx="0.8" />
        </svg>
      );
    case "windowsOther":
      // Neutral Windows 4-pane silhouette (never guesses Win 10 vs Win 11)
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="2.3" y="2.3" width="4.8" height="4.8" rx="0.7" stroke="currentColor" strokeWidth="1.25" />
          <rect x="8.9" y="2.3" width="4.8" height="4.8" rx="0.7" stroke="currentColor" strokeWidth="1.25" />
          <rect x="2.3" y="8.9" width="4.8" height="4.8" rx="0.7" stroke="currentColor" strokeWidth="1.25" />
          <rect x="8.9" y="8.9" width="4.8" height="4.8" rx="0.7" stroke="currentColor" strokeWidth="1.25" />
        </svg>
      );
    case "ubuntu":
      // Ubuntu Circle of Friends: ring with 3 radial satellite nodes
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="4.3" stroke="currentColor" strokeWidth="1.45" strokeDasharray="5.8 3.2" />
          <circle cx="3.1" cy="8" r="1.45" fill="currentColor" />
          <circle cx="10.7" cy="3.9" r="1.45" fill="currentColor" />
          <circle cx="10.7" cy="12.1" r="1.45" fill="currentColor" />
        </svg>
      );
    case "linuxOther":
      // Clean terminal prompt inside rounded desktop frame
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="2" y="2.5" width="12" height="11" rx="2.2" stroke="currentColor" strokeWidth="1.4" />
          <path d="M5 6.2 L7.2 8 L5 9.8" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" strokeLinejoin="round" />
          <path d="M8.4 10 H11.2" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
        </svg>
      );
    case "unknown":
    default:
      // Generic macOS desktop display silhouette
      return (
        <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <rect x="2" y="2.5" width="12" height="8.5" rx="1.8" stroke="currentColor" strokeWidth="1.4" />
          <path d="M6.2 13.5 H9.8 M8 11 V13.5" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
        </svg>
      );
  }
}

export function TransportGlyph({
  kind,
  status = "connected",
  size = 12,
}: {
  kind: PeerTransportKind | "none" | "unknown";
  status?: PeerTransportStatus;
  size?: number;
}) {
  const slashed = status === "interrupted";
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      {kind === "ethernet" ? (
        <>
          <rect x="2.8" y="3.2" width="10.4" height="7.6" rx="1.6" stroke="currentColor" strokeWidth="1.45" />
          <path d="M5.5 3.4 V5.6 M8 3.4 V5.6 M10.5 3.4 V5.6" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" />
          <path d="M8 10.8 V13.6 M5.6 13.6 H10.4" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
        </>
      ) : kind === "wifi" ? (
        <>
          <path d="M2.4 6.2 C5.6 3.5 10.4 3.5 13.6 6.2" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
          <path d="M4.6 8.8 C6.5 7.1 9.5 7.1 11.4 8.8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
          <circle cx="8" cy="12" r="1.25" fill="currentColor" />
        </>
      ) : kind === "bluetooth" ? (
        <path
          d="M5 4.8 L11 10.8 L8 13.8 V2.2 L11 5.2 L5 11.2"
          stroke="currentColor"
          strokeWidth="1.5"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      ) : kind === "lan" ? (
        <>
          <circle cx="8" cy="8" r="5.5" stroke="currentColor" strokeWidth="1.4" />
          <path d="M2.8 8 H13.2 M8 2.6 C9.8 4.4 9.8 11.6 8 13.4 M8 2.6 C6.2 4.4 6.2 11.6 8 13.4" stroke="currentColor" strokeWidth="1.2" />
        </>
      ) : kind === "none" ? (
        <>
          <circle cx="8" cy="8" r="5.2" stroke="currentColor" strokeWidth="1.4" />
          <path d="M5.2 8 H10.8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
        </>
      ) : (
        <>
          <circle cx="8" cy="8" r="5.5" stroke="currentColor" strokeWidth="1.35" strokeDasharray="2.5 2" />
          <path d="M6.6 6.4 C6.6 5.5 7.2 5 8 5 C8.9 5 9.5 5.6 9.5 6.3 C9.5 7.2 8.2 7.5 8.1 8.5" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" />
          <circle cx="8.1" cy="10.8" r="0.85" fill="currentColor" />
        </>
      )}
      {slashed ? (
        <path d="M2.2 13.8 L13.8 2.2" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" />
      ) : null}
    </svg>
  );
}

function RobotGlyph({ size = 14 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path d="M8 2.2 V4.4" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
      <circle cx="8" cy="2" r="1" fill="currentColor" />
      <rect x="3" y="4.6" width="10" height="7.4" rx="2" stroke="currentColor" strokeWidth="1.4" />
      <circle cx="6.1" cy="8.1" r="1" fill="currentColor" />
      <circle cx="9.9" cy="8.1" r="1" fill="currentColor" />
      <path d="M4.2 13.5 H6.4 M9.6 13.5 H11.8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

function CrownGlyph({ size = 11 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <path d="M2.2 12.2 L1.6 5.2 L5.4 8 L8 3.6 L10.6 8 L14.4 5.2 L13.8 12.2 H2.2 Z" />
    </svg>
  );
}

function ReadyGlyph({ ready, size = 10 }: { ready: boolean; size?: number }) {
  return ready ? (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path d="M3.2 8.4 L6.5 11.7 L12.8 4.8" stroke="currentColor" strokeWidth="2.1" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  ) : (
    <svg width={size} height={size} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <circle cx="8" cy="8" r="4.8" stroke="currentColor" strokeWidth="1.6" />
    </svg>
  );
}

export function platformShortLabel(platform: ComputerPlatform): string {
  switch (platform) {
    case "macOS": return "macOS";
    case "windows10": return "Win 10";
    case "windows11": return "Win 11";
    case "windowsOther": return "Windows";
    case "ubuntu": return "Ubuntu";
    case "linuxOther": return "Linux";
    case "unknown": return t("未知系统");
  }
}

export function platformFullLabel(platform: ComputerPlatform): string {
  switch (platform) {
    case "macOS": return "macOS";
    case "windows10": return "Windows 10";
    case "windows11": return "Windows 11";
    case "windowsOther": return "Windows";
    case "ubuntu": return "Ubuntu";
    case "linuxOther": return "Linux";
    case "unknown": return t("未知系统");
  }
}

export function formatMemberOSDetail(member: Pick<TopologyComputerNode, "platform" | "osVersion" | "osDistribution">): string {
  const base = platformFullLabel(member.platform);
  if (member.platform === "unknown") return base;
  if (member.platform === "linuxOther" && member.osDistribution) {
    const distro = member.osDistribution.trim();
    const label = distro ? `${distro[0].toUpperCase()}${distro.slice(1)}` : base;
    return member.osVersion ? `${label} ${member.osVersion}` : label;
  }
  if (member.osVersion) {
    if (member.platform === "windows10" || member.platform === "windows11") {
      return `${base} (${member.osVersion})`;
    }
    return `${base} ${member.osVersion}`;
  }
  return base;
}

export function presenceLabel(state: RoomPresenceState): string {
  switch (state) {
    case "online": return t("房间在线");
    case "offline": return t("房间离线");
    case "unknown": return t("在线状态未知");
  }
}

export function evidenceSourceLabel(source: RoomEvidenceSource): string {
  switch (source) {
    case "localDirect": return t("本机直采");
    case "freshHeartbeat": return t("实时心跳");
    case "hostReport": return t("房主上报");
    case "staleReport": return t("状态已过期");
    case "unavailable": return t("无底层证据");
  }
}

export function dataSourceLabel(source: RoomTopologyModel["dataSource"]): string {
  switch (source) {
    case "v2Authority": return t("v2 权威视图");
    case "v1Bridge": return t("v1 桥接");
    case "simulatedPreview": return t("模拟数据");
    case "unavailable": return t("实时不可用");
  }
}

export function emergencyDisplayLabel(
  kind: EmergencyDisplayKind,
  lastKnownState?: "latched" | "notLatched" | null,
): string {
  switch (kind) {
    case "localLatched": return t("本机已锁存急停");
    case "remoteLatched": return t("已收到远端急停锁存报告");
    case "staleExpired":
      return lastKnownState === "latched"
        ? t("最后已知急停锁存状态已过期")
        : t("最后已知急停状态已过期");
    case "unknown": return t("对端急停状态未知");
    case "notLatched": return t("未锁存");
  }
}

function shortDeviceID(deviceID: string | null): string {
  if (!deviceID) return t("设备 ID 未知");
  if (deviceID.length <= 13) return deviceID;
  return `${deviceID.slice(0, 8)}…${deviceID.slice(-4)}`;
}

export function robotStateLabel(state: RobotConnectionState): string {
  switch (state) {
    case "connected": return t("正常连接");
    case "connecting": return t("连接中");
    case "interrupted": return t("连接中断");
    case "disconnected": return t("未连接");
    case "unknown": return t("未知");
  }
}

export function robotMediumLabel(medium: RobotLinkMedium): string {
  switch (medium) {
    case "ethernet": return t("以太网");
    case "wifi": return t("Wi-Fi");
    case "none": return t("无链路");
    case "unknown": return t("未知");
  }
}

export function transportKindLabel(kind: PeerTransportKind): string {
  switch (kind) {
    case "ethernet": return t("以太网");
    case "wifi": return t("Wi-Fi");
    case "bluetooth": return t("蓝牙");
    case "lan": return t("局域网");
  }
}

export function transportStatusLabel(status: PeerTransportStatus): string {
  switch (status) {
    case "connected": return t("正常");
    case "degraded": return t("波动/重连中");
    case "interrupted": return t("已中断");
  }
}

function robotBadgeGlyphKind(member: TopologyComputerNode): PeerTransportKind | "none" | "unknown" {
  if (member.robotState === "disconnected") return "none";
  if (member.robotState === "unknown") return "unknown";
  if (member.robotMedium === "ethernet" || member.robotMedium === "wifi") return member.robotMedium;
  return "unknown";
}

function robotBadgeGlyphStatus(state: RobotConnectionState): PeerTransportStatus {
  if (state === "interrupted") return "interrupted";
  if (state === "connecting") return "degraded";
  return "connected";
}

export interface PracticeRoomTopologyProps {
  model: RoomTopologyModel;
  busy?: boolean;
  /** Optional width override for deterministic tests / snapshots. */
  forcedWidth?: number;
  onAssignStation?: (memberId: number, station: number | null) => void;
  onRequestKick?: (member: { id: number; name: string }) => void;
  /** Preview-only hooks: never provided in live room mode. */
  onPreviewCycleRobot?: (memberId: number) => void;
  onPreviewToggleTransport?: (linkId: string, kind: PeerTransportKind) => void;
}

export function PracticeRoomTopology({
  model,
  busy = false,
  forcedWidth,
  onAssignStation,
  onRequestKick,
  onPreviewCycleRobot,
  onPreviewToggleTransport,
}: PracticeRoomTopologyProps) {
  const wrapRef = useRef<HTMLDivElement | null>(null);
  const [measuredWidth, setMeasuredWidth] = useState<number>(forcedWidth ?? 820);
  const [selectedId, setSelectedId] = useState<number | null>(null);

  useEffect(() => {
    if (typeof forcedWidth === "number") {
      setMeasuredWidth(forcedWidth);
      return;
    }
    const el = wrapRef.current;
    if (!el) return;
    const update = () => {
      const w = el.clientWidth;
      if (w > 0) setMeasuredWidth(w);
    };
    update();
    if (typeof ResizeObserver !== "undefined") {
      const ro = new ResizeObserver(() => update());
      ro.observe(el);
      return () => ro.disconnect();
    }
    return undefined;
  }, [forcedWidth]);

  // Clear selection if selected member left or was kicked.
  const activeSelectedId = useMemo(() => {
    if (selectedId === null) return null;
    return model.members.some((m) => m.id === selectedId) ? selectedId : null;
  }, [model.members, selectedId]);

  const selectedMember = useMemo(
    () => model.members.find((m) => m.id === activeSelectedId) ?? null,
    [model.members, activeSelectedId],
  );

  const layout = useMemo(
    () => computeRoomTopologyLayout(model, forcedWidth ?? measuredWidth),
    [model, forcedWidth, measuredWidth],
  );

  const unassignedCount = model.members.filter((m) => m.station === null).length;
  const redCount = model.members.filter((m) => m.station !== null && m.station < 3).length;
  const blueCount = model.members.filter((m) => m.station !== null && m.station >= 3).length;

  const canInteractAssign = model.canAssignStations && !busy && Boolean(onAssignStation);
  const canUnassignSelected = Boolean(
    canInteractAssign &&
    model.canUnassignStations &&
    selectedMember &&
    selectedMember.station !== null,
  );

  const handleAssign = (memberId: number, station: number | null) => {
    if (!canInteractAssign || !onAssignStation) return;
    onAssignStation(memberId, station);
    setSelectedId(null);
  };

  const selectedPeerLinks: { link: TopologyPeerLink; peer: TopologyComputerNode }[] = useMemo(() => {
    if (!selectedMember) return [];
    const byId = new Map(model.members.map((m) => [m.id, m]));
    return model.peerLinks
      .filter((l) => l.fromId === selectedMember.id || l.toId === selectedMember.id)
      .map((link) => {
        const peerId = link.fromId === selectedMember.id ? link.toId : link.fromId;
        const peer = byId.get(peerId);
        return peer ? { link, peer } : null;
      })
      .filter((item): item is { link: TopologyPeerLink; peer: TopologyComputerNode } => item !== null);
  }, [model.members, model.peerLinks, selectedMember]);

  const emergencySummary = useMemo(() => summarizeRoomTopologySafety(model), [model]);
  const memberById = useMemo(() => new Map(model.members.map((m) => [m.id, m])), [model.members]);

  const formatOriginLabel = (memberId: number): string => {
    const originNode = memberById.get(memberId);
    return originNode
      ? format("触发来源：%@ (#%d)", originNode.name, memberId)
      : format("触发成员 #%d", memberId);
  };

  const hintText = selectedMember && canInteractAssign
    ? model.canUnassignStations
      ? format("已选中 %@ — 点击空的红/蓝站位分配，或点击虚线圆圈取消站位", selectedMember.name)
      : format("已选中 %@ — 点击空的红/蓝站位分配", selectedMember.name)
    : canInteractAssign
      ? t("点击任意电脑选中，再点击空的红/蓝站位分配，或点击已分配电脑取消站位。")
      : t("仅房主可分配站位；点击电脑节点可查看设备、机器人与链路明细。");

  return (
    <div
      className="topo-root"
      data-testid="room-topology"
      data-simulated={model.isSimulatedPreview ? "true" : "false"}
      data-protocol={model.protocolVersion}
      data-stale={model.isStale ? "true" : "false"}
    >
      {emergencySummary.shouldShowStrip ? (
        <div
          className={`topo-safety-strip${emergencySummary.hasRoomWideEstop ? " tone-danger" : " tone-warning"}`}
          role="status"
          data-testid="topo-safety-strip"
        >
          <div className="topo-safety-strip-head">
            <span className="topo-safety-strip-title">{t("急停锁存与状态新鲜度提示")}</span>
            <div className="topo-safety-strip-badges">
              {emergencySummary.hasRoomWideEstop ? (
                <span className="badge tone-danger" data-testid="topo-estop-room-badge">
                  {t("房间急停已触发")}
                </span>
              ) : null}
              {emergencySummary.localLatched.length > 0 ? (
                <span className="badge tone-danger" data-testid="topo-estop-local-latched">
                  {format("本机已锁存：%@", emergencySummary.localLatched.map((m) => m.name).join(", "))}
                </span>
              ) : null}
              {emergencySummary.remoteLatched.length > 0 ? (
                <span className="badge tone-danger" data-testid="topo-estop-remote-latched">
                  {format("已收到远端锁存报告：%@", emergencySummary.remoteLatched.map((m) => m.name).join(", "))}
                </span>
              ) : null}
              {emergencySummary.activeOrigins.map((origin) => (
                <span
                  key={`origin-${origin.memberId}`}
                  className="badge tone-danger mono"
                  data-testid="topo-estop-origin"
                  data-origin-member-id={String(origin.memberId)}
                >
                  {origin.displayName
                    ? format("触发来源：%@ (#%d)", origin.displayName, origin.memberId)
                    : format("触发成员 #%d", origin.memberId)}
                </span>
              ))}
              {emergencySummary.incidentSequences.map((seq) => (
                <span
                  key={`inc-${seq}`}
                  className="badge secondary mono"
                  data-testid="topo-estop-incident"
                >
                  {format("事件 #%@", seq)}
                </span>
              ))}
              {emergencySummary.staleExpired.length > 0 ? (
                <span className="badge tone-warning" data-testid="topo-estop-stale-expired">
                  {format("最后已知状态已过期：%@", emergencySummary.staleExpired.map((m) => m.name).join(", "))}
                </span>
              ) : null}
              {emergencySummary.staleLastKnownLatched.length > 0 ? (
                <span className="badge tone-warning" data-testid="topo-estop-stale-last-latched">
                  {format("最后已知急停已锁存（已过期）：%@", emergencySummary.staleLastKnownLatched.map((m) => m.name).join(", "))}
                </span>
              ) : null}
              {!model.isStale && emergencySummary.staleRemoteEvidence.length > 0 ? (
                <span className="badge tone-warning" data-testid="topo-remote-evidence-stale">
                  {format("远端报告已过期：%@", emergencySummary.staleRemoteEvidence.map((m) => m.name).join(", "))}
                </span>
              ) : null}
              {emergencySummary.unknownPeers.length > 0 ? (
                <span className="badge secondary" data-testid="topo-estop-unknown-peers">
                  {format("对端状态未知：%@", emergencySummary.unknownPeers.map((m) => m.name).join(", "))}
                </span>
              ) : null}
            </div>
          </div>
          <div className="topo-safety-strip-note">
            {model.isStale
              ? t("房主状态已过期，远端在线/机器人/急停状态均已降级为未知。")
              : emergencySummary.staleRemoteEvidence.length > 0
                ? t("失联或超期成员的机器人/急停报告已过期并降级为未知，不代表该节点已停止或安全。")
                : t("仅反映各节点直接观测或最新有效报告，不代表未回报节点已停止。")}
          </div>
        </div>
      ) : null}

      <div className={`topo-hint${selectedMember && canInteractAssign ? "" : " neutral"}`} data-testid="topo-hint">
        <span>{hintText}</span>
        {selectedMember ? (
          <button
            type="button"
            className="btn compact"
            style={{ marginLeft: "auto" }}
            data-testid="topo-clear-selection"
            onClick={() => setSelectedId(null)}
          >
            {t("取消选中")}
          </button>
        ) : null}
      </div>

      <div className="topo-stage-wrap" ref={wrapRef}>
        <div
          className="topo-canvas"
          data-testid="topo-canvas"
          data-layout-mode={layout.mode}
          style={{ height: `${layout.height}px` }}
        >
          {/* SVG vector layer: dashed unassigned circle, alliance rounded rects, robot dashed lines, peer dashed curves */}
          <svg
            className="topo-svg"
            viewBox={`0 0 ${layout.width} ${layout.height}`}
            preserveAspectRatio="none"
            aria-hidden="true"
          >
            <circle
              className={`topo-unassigned-ring${canUnassignSelected ? " drop-ready" : ""}`}
              cx={layout.circleCenter.x}
              cy={layout.circleCenter.y}
              r={layout.circleRadius}
            />

            <rect
              className="topo-alliance-rect red"
              x={layout.redAllianceRect.x}
              y={layout.redAllianceRect.y}
              width={layout.redAllianceRect.w}
              height={layout.redAllianceRect.h}
              rx={12}
              ry={12}
            />
            <rect
              className="topo-alliance-rect blue"
              x={layout.blueAllianceRect.x}
              y={layout.blueAllianceRect.y}
              width={layout.blueAllianceRect.w}
              height={layout.blueAllianceRect.h}
              rx={12}
              ry={12}
            />

            {/* Peer-to-peer room communication dashed curves */}
            {layout.peerLinks.map((pl) => (
              <path
                key={pl.link.id}
                className={`topo-peer-line status-${pl.overallStatus}${pl.link.stale ? " is-stale" : ""}`}
                data-testid={`topo-peer-line-${pl.link.id}`}
                data-stale={pl.link.stale ? "true" : "false"}
                data-transports={pl.link.transports.map((tr) => tr.kind).join(",")}
                d={`M ${pl.from.x} ${pl.from.y} Q ${pl.control.x} ${pl.control.y} ${pl.to.x} ${pl.to.y}`}
              />
            ))}

            {/* Computer <-> Robot dashed lines */}
            {layout.computers.map((c) => (
              <line
                key={`rline-${c.member.id}`}
                className={`topo-robot-line state-${c.member.robotState}${c.member.robotStale ? " is-stale" : ""}`}
                data-testid={`topo-robot-line-${c.member.id}`}
                data-stale={c.member.robotStale ? "true" : "false"}
                x1={c.robotLineStart.x}
                y1={c.robotLineStart.y}
                x2={c.robotLineEnd.x}
                y2={c.robotLineEnd.y}
              />
            ))}
          </svg>

          {/* Unassigned circle click target when host wants to unassign */}
          {canUnassignSelected && selectedMember ? (
            <button
              type="button"
              className="topo-ring-target"
              data-testid="topo-unassign-circle"
              aria-label={format("点击将 %@ 移回未分配圆圈", selectedMember.name)}
              style={{
                width: `${layout.circleRadius * 1.4}px`,
                height: `${layout.circleRadius * 1.4}px`,
                transform: `translate3d(${Math.round(layout.circleCenter.x - layout.circleRadius * 0.7)}px, ${Math.round(layout.circleCenter.y - layout.circleRadius * 0.7)}px, 0)`,
              }}
              onClick={() => handleAssign(selectedMember.id, null)}
            />
          ) : null}

          {/* Subtle unassigned circle caption (positioned at top edge of circle when empty or unobscured) */}
          {unassignedCount === 0 || layout.peerLinks.length === 0 ? (
            <div
              className="topo-ring-label"
              data-testid="topo-ring-label"
              style={{
                left: `${layout.circleCenter.x}px`,
                top: `${layout.circleCenter.y}px`,
              }}
            >
              <span>{unassignedCount === 0 ? t("全部已分配") : t("未分配区域")}</span>
              {canUnassignSelected ? <span>{t("移回未分配")}</span> : null}
            </div>
          ) : null}

          {/* Red & Blue Alliance headers */}
          <div
            className="topo-alliance-header red"
            style={{
              width: `${layout.redAllianceRect.w}px`,
              transform: `translate3d(${layout.redAllianceRect.x}px, ${layout.redAllianceRect.y + 3}px, 0)`,
            }}
          >
            <span>{t("红方联盟")}</span>
            <span className="topo-alliance-count">{redCount}/3</span>
          </div>
          <div
            className="topo-alliance-header blue"
            style={{
              width: `${layout.blueAllianceRect.w}px`,
              transform: `translate3d(${layout.blueAllianceRect.x}px, ${layout.blueAllianceRect.y + 3}px, 0)`,
            }}
          >
            <span>{t("蓝方联盟")}</span>
            <span className="topo-alliance-count">{blueCount}/3</span>
          </div>

          {/* 6 Alliance Slots */}
          {layout.slots.map((slot) => {
            const occupied = slot.occupantId !== null;
            const canDropHere = Boolean(canInteractAssign && selectedMember && !occupied);
            const slotClass = `topo-slot ${slot.alliance}${canDropHere ? " assignable" : ""}`;
            const style = {
              width: `${slot.rect.w}px`,
              height: `${slot.rect.h}px`,
              transform: `translate3d(${slot.rect.x}px, ${slot.rect.y}px, 0)`,
            };
            if (canDropHere && selectedMember) {
              return (
                <button
                  key={slot.station}
                  type="button"
                  className={slotClass}
                  data-testid={`topo-slot-${slot.station}`}
                  aria-label={format("点击将 %@ 分配至 %@", selectedMember.name, stationLabel(slot.station))}
                  style={style}
                  onClick={() => handleAssign(selectedMember.id, slot.station)}
                >
                  <span className="topo-slot-label">{stationLabel(slot.station)}</span>
                  <span className="topo-slot-empty-hint">{t("点击放入")}</span>
                </button>
              );
            }
            return (
              <div
                key={slot.station}
                className={slotClass}
                data-testid={`topo-slot-${slot.station}`}
                style={style}
              >
                <span className="topo-slot-label">{stationLabel(slot.station)}</span>
                {!occupied ? <span className="topo-slot-empty-hint">{t("空位")}</span> : null}
              </div>
            );
          })}

          {/* Peer-to-peer multi-transport icon pills */}
          {layout.peerLinks.map((pl) => (
            <div
              key={`pbadge-${pl.link.id}`}
              className={`topo-peer-badge status-${pl.overallStatus}${pl.link.stale ? " is-stale" : ""}`}
              data-testid={`topo-peer-badge-${pl.link.id}`}
              data-stale={pl.link.stale ? "true" : "false"}
              data-transports={pl.link.transports.map((tr) => tr.kind).join(",")}
              style={{
                width: `${pl.badgeRect.w}px`,
                height: `${pl.badgeRect.h}px`,
                transform: `translate3d(${pl.badgeRect.x}px, ${pl.badgeRect.y}px, 0)`,
              }}
              title={
                pl.link.transports
                  .map((tr) =>
                    `${transportKindLabel(tr.kind)}: ${tr.conflict ? t("协议冲突") : transportStatusLabel(tr.status)}`,
                  )
                  .join(" · ") + (pl.link.stale ? ` · ${t("数据已过期")}` : "")
              }
            >
              {pl.link.transports.map((tr) => (
                <span
                  key={tr.kind}
                  className={`topo-transport-icon status-${tr.status}`}
                  data-testid={`topo-peer-transport-${pl.link.id}-${tr.kind}`}
                  data-status={tr.status}
                  data-conflict={tr.conflict ? "true" : "false"}
                >
                  <TransportGlyph kind={tr.kind} status={tr.status} size={11} />
                </span>
              ))}
            </div>
          ))}

          {/* Computer <-> Robot medium badges */}
          {layout.computers.map((c) => (
            <div
              key={`rbadge-${c.member.id}`}
              className={`topo-robot-link-badge state-${c.member.robotState}${c.member.robotStale ? " is-stale" : ""}`}
              data-testid={`topo-robot-link-badge-${c.member.id}`}
              data-robot-state={c.member.robotState}
              data-robot-medium={c.member.robotMedium}
              data-stale={c.member.robotStale ? "true" : "false"}
              style={{
                transform: `translate3d(${c.robotBadgeCenter.x - 10}px, ${c.robotBadgeCenter.y - 10}px, 0)`,
              }}
              title={`${t("机器人连接")}: ${robotStateLabel(c.member.robotState)} (${robotMediumLabel(c.member.robotMedium)})${c.member.robotStale ? ` · ${t("远端报告已过期")}` : ""}`}
            >
              <TransportGlyph
                kind={robotBadgeGlyphKind(c.member)}
                status={robotBadgeGlyphStatus(c.member.robotState)}
                size={11}
              />
            </div>
          ))}

          {/* Robot chips (outside circle when unassigned, outside alliance when assigned) */}
          {layout.computers.map((c) => (
            <button
              key={`robot-${c.member.id}`}
              type="button"
              className={`topo-robot state-${c.member.robotState}${c.member.robotStale ? " is-stale" : ""}`}
              data-testid={`topo-robot-${c.member.id}`}
              data-robot-state={c.member.robotState}
              data-stale={c.member.robotStale ? "true" : "false"}
              aria-label={`${format("%@ 的机器人（%@）", c.member.name, robotStateLabel(c.member.robotState))}${c.member.robotStale ? t("（已过期）") : ""}`}
              title={`${c.member.name} · ${t("机器人")}: ${robotStateLabel(c.member.robotState)} · ${robotMediumLabel(c.member.robotMedium)}${c.member.robotStale ? ` · ${t("远端报告已过期")}` : ""}`}
              style={{
                width: `${c.robotRect.w}px`,
                height: `${c.robotRect.h}px`,
                transform: `translate3d(${c.robotRect.x}px, ${c.robotRect.y}px, 0)`,
              }}
              onClick={() => setSelectedId((prev) => (prev === c.member.id ? null : c.member.id))}
            >
              <RobotGlyph size={13} />
              {c.member.robotLabel ? (
                <span className="topo-robot-label">{c.member.robotLabel}</span>
              ) : null}
            </button>
          ))}

          {/* Computer cards (animated smoothly between unassigned circle and alliance slots) */}
          {layout.computers.map((c) => {
            const m = c.member;
            const isSelected = activeSelectedId === m.id;
            const emergencyKind = classifyEmergencyDisplay(m);
            const isLatched = emergencyKind === "localLatched" || emergencyKind === "remoteLatched";
            const isOrigin = isLatched && m.emergencyOriginMemberId === m.id;
            const remoteEvidenceStale = m.remoteEvidenceStale || isMemberRemoteEvidenceStale(m);
            const presenceCls = m.presenceState === "online" ? "online" : m.presenceState === "offline" ? "offline" : "unknown";
            const cls = [
              "topo-computer",
              m.isLocal ? "is-local" : "",
              isSelected ? "is-selected" : "",
              m.presenceState === "offline" ? "is-offline" : "",
              m.presenceState === "unknown" || m.presenceStale || remoteEvidenceStale ? "is-stale" : "",
              isLatched ? "is-estop" : "",
              isOrigin ? "is-estop-origin" : "",
            ]
              .filter(Boolean)
              .join(" ");
            const estopPillTitle = isLatched
              ? [
                emergencyDisplayLabel(emergencyKind, m.emergencyLastKnownState),
                m.emergencyOriginMemberId !== null ? formatOriginLabel(m.emergencyOriginMemberId) : null,
                m.emergencyIncidentSequence ? format("事件 #%@", m.emergencyIncidentSequence) : null,
              ]
                .filter(Boolean)
                .join(" · ")
              : "";
            const stalePillTitle = emergencyKind === "staleExpired" && m.robotStale
              ? `${emergencyDisplayLabel(emergencyKind, m.emergencyLastKnownState)} · ${t("机器人报告已过期")}`
              : emergencyKind === "staleExpired"
                ? emergencyDisplayLabel(emergencyKind, m.emergencyLastKnownState)
                : m.robotStale
                  ? t("机器人报告已过期")
                  : t("数据已过期");
            return (
              <button
                key={`pc-${m.id}`}
                type="button"
                className={cls}
                data-testid={`topo-computer-${m.id}`}
                data-platform={m.platform}
                data-presence={m.presenceState}
                data-stale={m.presenceStale || remoteEvidenceStale ? "true" : "false"}
                data-remote-evidence-stale={remoteEvidenceStale ? "true" : "false"}
                data-emergency={emergencyKind}
                data-emergency-origin={isOrigin ? "true" : "false"}
                data-station={m.station === null ? "unassigned" : String(m.station)}
                data-simulated={m.isSimulated ? "true" : "false"}
                aria-pressed={isSelected}
                style={{
                  width: `${c.rect.w}px`,
                  height: `${c.rect.h}px`,
                  transform: `translate3d(${c.rect.x}px, ${c.rect.y}px, 0)`,
                }}
                onClick={() => setSelectedId((prev) => (prev === m.id ? null : m.id))}
              >
                <div className="topo-computer-top">
                  <span className="topo-os-icon" title={formatMemberOSDetail(m)}>
                    <PlatformIcon platform={m.platform} size={13} />
                  </span>
                  <span className="topo-computer-name">{m.name}</span>
                  {m.isHost ? (
                    <span className="topo-host-crown" title={t("房主")}>
                      <CrownGlyph size={11} />
                    </span>
                  ) : null}
                  <span
                    className={`topo-ready-pill ${m.isReady ? "ready" : "not-ready"}`}
                    title={m.isReady ? t("已准备") : t("未准备")}
                  >
                    <ReadyGlyph ready={m.isReady} size={9} />
                  </span>
                </div>
                <div className="topo-computer-meta">
                  <span
                    className={`topo-conn-dot ${presenceCls}`}
                    data-testid={`topo-presence-dot-${m.id}`}
                    data-presence={m.presenceState}
                    title={presenceLabel(m.presenceState)}
                  />
                  <span className="topo-os-tag">{platformShortLabel(m.platform)}</span>
                  {isLatched ? (
                    <span
                      className="topo-mini-tag estop"
                      data-testid={`topo-estop-pill-${m.id}`}
                      title={estopPillTitle}
                    >
                      {t("急停")}
                    </span>
                  ) : emergencyKind === "staleExpired" || remoteEvidenceStale ? (
                    <span
                      className="topo-mini-tag stale"
                      data-testid={`topo-stale-pill-${m.id}`}
                      title={stalePillTitle}
                    >
                      {t("过期")}
                    </span>
                  ) : null}
                  {m.isLocal ? <span className="topo-mini-tag local">{t("本机", "topology-card")}</span> : null}
                  {m.isSimulated ? <span className="topo-mini-tag sim">{t("模拟")}</span> : null}
                </div>
              </button>
            );
          })}
        </div>
      </div>

      {/* Selected Computer Inspector */}
      {selectedMember ? (() => {
        const selectedEmergencyKind = classifyEmergencyDisplay(selectedMember);
        const presenceBadgeTone =
          selectedMember.presenceState === "online"
            ? "tone-success"
            : selectedMember.presenceState === "offline"
              ? "tone-warning"
              : "secondary";
        const emergencyBadgeTone =
          selectedEmergencyKind === "localLatched" || selectedEmergencyKind === "remoteLatched"
            ? "tone-danger"
            : selectedEmergencyKind === "staleExpired"
              ? "tone-warning"
              : "secondary";
        return (
        <div className="topo-inspector" data-testid="topo-inspector">
          <div className="topo-inspector-head">
            <PlatformIcon platform={selectedMember.platform} size={15} />
            <span className="topo-inspector-title">{selectedMember.name}</span>
            <span className="badge secondary" data-testid="topo-inspector-os">{formatMemberOSDetail(selectedMember)}</span>
            {selectedMember.isHost ? <span className="badge tone-accent">{t("房主")}</span> : null}
            {selectedMember.isLocal ? <span className="badge tone-accent">{t("本机")}</span> : null}
            {selectedMember.isSimulated ? <span className="badge tone-warning">{t("模拟")}</span> : null}
            <span className={`badge ${presenceBadgeTone}`} data-testid="topo-inspector-presence">
              {presenceLabel(selectedMember.presenceState)}
            </span>
            {selectedMember.remoteEvidenceStale || selectedMember.presenceStale || model.isStale ? (
              <span className="badge tone-warning" data-testid="topo-inspector-stale">
                {!model.isStale && !selectedMember.presenceStale && selectedMember.remoteEvidenceStale
                  ? t("远端报告已过期")
                  : t("数据已过期")}
              </span>
            ) : null}
            <span className={`badge ${selectedMember.isReady ? "tone-success" : "secondary"}`}>
              {selectedMember.isReady ? t("已准备") : t("未准备")}
            </span>
          </div>

          <div className="topo-inspector-grid">
            <div className="topo-inspector-cell">
              <span className="topo-inspector-label">{t("设备身份与数据来源")}</span>
              <div className="topo-inspector-value">
                <span
                  className="badge secondary mono"
                  data-testid="topo-inspector-device-id"
                  title={selectedMember.deviceID ?? t("设备 ID 未知")}
                >
                  {shortDeviceID(selectedMember.deviceID)}
                </span>
                <span className="badge secondary" data-testid="topo-inspector-source">
                  {dataSourceLabel(model.dataSource)}
                </span>
                <span className="badge secondary" data-testid="topo-inspector-presence-evidence">
                  {evidenceSourceLabel(selectedMember.presenceEvidence)}
                </span>
              </div>
            </div>

            <div className="topo-inspector-cell">
              <span className="topo-inspector-label">{t("急停状态")}</span>
              <div className="topo-inspector-value">
                <span className={`badge ${emergencyBadgeTone}`} data-testid="topo-inspector-emergency">
                  {emergencyDisplayLabel(selectedEmergencyKind, selectedMember.emergencyLastKnownState)}
                </span>
                <span className="badge secondary" data-testid="topo-inspector-emergency-evidence">
                  {evidenceSourceLabel(selectedMember.emergencyEvidence)}
                </span>
                {selectedMember.emergencyIncidentSequence ? (
                  <span className="badge secondary mono" data-testid="topo-inspector-emergency-seq">
                    {format("事件 #%@", selectedMember.emergencyIncidentSequence)}
                  </span>
                ) : null}
                {selectedMember.emergencyOriginMemberId !== null ? (
                  <span
                    className="badge secondary mono"
                    data-testid="topo-inspector-emergency-origin"
                    data-origin-member-id={String(selectedMember.emergencyOriginMemberId)}
                  >
                    {formatOriginLabel(selectedMember.emergencyOriginMemberId)}
                  </span>
                ) : null}
                {selectedEmergencyKind === "staleExpired" && selectedMember.emergencyLastKnownState ? (
                  <span className="badge secondary" data-testid="topo-inspector-emergency-last-known">
                    {selectedMember.emergencyLastKnownState === "latched"
                      ? t("最后已知：已锁存")
                      : t("最后已知：未锁存")}
                  </span>
                ) : null}
              </div>
            </div>

            <div className="topo-inspector-cell">
              <span className="topo-inspector-label">{t("机器人连接")}</span>
              <div className="topo-inspector-value">
                <span
                  className={`badge ${
                    selectedMember.robotState === "connected"
                      ? "tone-success"
                      : selectedMember.robotState === "connecting"
                        ? "tone-warning"
                        : selectedMember.robotState === "interrupted"
                          ? "tone-danger"
                          : "secondary"
                  }`}
                  data-testid="topo-inspector-robot-state"
                >
                  {robotStateLabel(selectedMember.robotState)}
                </span>
                <span className="badge secondary">
                  <TransportGlyph
                    kind={robotBadgeGlyphKind(selectedMember)}
                    status={robotBadgeGlyphStatus(selectedMember.robotState)}
                    size={11}
                  />
                  {robotMediumLabel(selectedMember.robotMedium)}
                </span>
                <span className="badge secondary" data-testid="topo-inspector-robot-evidence">
                  {evidenceSourceLabel(selectedMember.robotEvidence)}
                </span>
                {selectedMember.robotStale ? (
                  <span className="badge tone-warning" data-testid="topo-inspector-robot-stale">
                    {t("机器人报告已过期")}
                  </span>
                ) : null}
                {model.isSimulatedPreview && onPreviewCycleRobot ? (
                  <button
                    type="button"
                    className="btn compact"
                    data-testid="topo-preview-cycle-robot"
                    onClick={() => onPreviewCycleRobot(selectedMember.id)}
                  >
                    {t("切换机器人模拟状态")}
                  </button>
                ) : null}
              </div>
            </div>

            <div className="topo-inspector-cell">
              <span className="topo-inspector-label">{t("电脑间通信链路")}</span>
              <div className="topo-inspector-value">
                {selectedPeerLinks.length === 0 ? (
                  <span className="secondary">{t("当前无其他电脑连接")}</span>
                ) : (
                  selectedPeerLinks.map(({ link, peer }) => (
                    <span key={link.id} className="room-inline-row" style={{ gap: "4px" }}>
                      <span className="fs11 w-medium">{peer.name}:</span>
                      {model.isSimulatedPreview && onPreviewToggleTransport
                        ? (["ethernet", "wifi", "bluetooth"] as PeerTransportKind[]).map((kind) => {
                          const found = link.transports.find((tr) => tr.kind === kind);
                          const statusLabel = found ? transportStatusLabel(found.status) : t("未连接");
                          return (
                            <button
                              key={kind}
                              type="button"
                              className="topo-pill-btn"
                              aria-pressed={found?.status === "connected"}
                              data-testid={`topo-toggle-transport-${link.id}-${kind}`}
                              title={`${transportKindLabel(kind)} · ${statusLabel}`}
                              onClick={() => onPreviewToggleTransport(link.id, kind)}
                            >
                              <TransportGlyph
                                kind={kind}
                                status={found ? found.status : "interrupted"}
                                size={11}
                              />
                              <span>{transportKindLabel(kind)}</span>
                            </button>
                          );
                        })
                        : (
                          <>
                            {link.transports.map((tr) => (
                              <span
                                key={tr.kind}
                                className={`badge ${
                                  tr.status === "connected"
                                    ? "tone-accent"
                                    : tr.status === "degraded"
                                      ? "tone-warning"
                                      : "tone-danger"
                                }`}
                                data-testid={`topo-inspector-link-${link.id}-${tr.kind}`}
                              >
                                <TransportGlyph kind={tr.kind} status={tr.status} size={11} />
                                {transportKindLabel(tr.kind)} · {tr.conflict ? t("协议冲突") : transportStatusLabel(tr.status)}
                              </span>
                            ))}
                            {link.stale ? (
                              <span
                                className="badge tone-warning"
                                data-testid={`topo-inspector-peer-link-stale-${link.id}`}
                              >
                                {t("数据已过期")}
                              </span>
                            ) : null}
                          </>
                        )}
                    </span>
                  ))
                )}
              </div>
            </div>

            {canInteractAssign ? (
              <div className="topo-inspector-cell">
                <span className="topo-inspector-label">{t("站位操作")}</span>
                <div className="topo-inspector-actions">
                  <select
                    className="room-select"
                    style={{ width: "auto", minWidth: "150px", height: "26px" }}
                    data-testid="topo-inspector-station-select"
                    aria-label={format("%@ 联盟站位", selectedMember.name)}
                    value={selectedMember.station === null ? "unassigned" : String(selectedMember.station)}
                    onChange={(e) => {
                      const val = e.target.value;
                      handleAssign(selectedMember.id, val === "unassigned" ? null : Number(val));
                    }}
                  >
                    {model.canUnassignStations || selectedMember.station === null ? (
                      <option value="unassigned" disabled={!model.canUnassignStations}>
                        {t("未分配")}
                      </option>
                    ) : null}
                    {ROOM_STATIONS.map((station) => {
                      const owner = model.members.find((other) => other.id !== selectedMember.id && other.station === station);
                      return (
                        <option key={station} value={String(station)} disabled={Boolean(owner)}>
                          {owner
                            ? format("%@ · 已由 %@ 使用", stationLabel(station), owner.name)
                            : stationLabel(station)}
                        </option>
                      );
                    })}
                  </select>

                  {model.canUnassignStations && selectedMember.station !== null ? (
                    <button
                      type="button"
                      className="btn compact"
                      data-testid="topo-inspector-unassign"
                      onClick={() => handleAssign(selectedMember.id, null)}
                    >
                      {t("移回未分配")}
                    </button>
                  ) : null}

                  {model.canKickMembers && !selectedMember.isHost && onRequestKick ? (
                    <button
                      type="button"
                      className="btn compact danger-text"
                      data-testid="topo-inspector-kick"
                      onClick={() => onRequestKick({ id: selectedMember.id, name: selectedMember.name })}
                    >
                      {t("移出")}
                    </button>
                  ) : null}
                </div>
              </div>
            ) : null}
          </div>
        </div>
        );
      })() : null}

      {/* Compact Legend */}
      <div className="topo-legend" data-testid="topo-legend">
        <span className="topo-legend-group">
          <span className="topo-legend-item">
            <TransportGlyph kind="ethernet" size={11} />
            <span>{t("以太网")}</span>
          </span>
          <span className="topo-legend-item">
            <TransportGlyph kind="wifi" size={11} />
            <span>{t("Wi-Fi")}</span>
          </span>
          <span className="topo-legend-item">
            <TransportGlyph kind="bluetooth" size={11} />
            <span>{t("蓝牙")}</span>
          </span>
          <span className="topo-legend-item" style={{ color: "var(--danger)" }}>
            <TransportGlyph kind="ethernet" status="interrupted" size={11} />
            <span>{t("已中断")}</span>
          </span>
        </span>
        <span className="topo-legend-sep" aria-hidden="true" />
        <span className="topo-legend-group">
          <span className="topo-legend-item" style={{ color: "var(--success-text)" }}>
            <RobotGlyph size={11} />
            <span>{t("正常连接")}</span>
          </span>
          <span className="topo-legend-item" style={{ color: "var(--warning-text)" }}>
            <RobotGlyph size={11} />
            <span>{t("连接中")}</span>
          </span>
          <span className="topo-legend-item" style={{ color: "var(--danger)" }}>
            <RobotGlyph size={11} />
            <span>{t("连接中断")}</span>
          </span>
          <span className="topo-legend-item">
            <RobotGlyph size={11} />
            <span>{t("未连接")} / {t("未知")}</span>
          </span>
        </span>
        <span className="topo-legend-sep" aria-hidden="true" />
        <span className="topo-legend-item">{t("房间在线不等同于机器人已连接")}</span>
      </div>
    </div>
  );
}
