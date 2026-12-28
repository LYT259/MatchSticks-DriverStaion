// Strictly isolated topology visualization preview mode for validating unimplemented §2.5 fields
// (unassigned circle, multi-OS icons, 1/2/3-way links & drops, robot link states) without touching
// real `roomApi`, real `CoreStatus`, real E-Stop, or live room sessions.

import { useState } from "react";
import { Panel } from "./Panel";
import { PracticeRoomTopology } from "./PracticeRoomTopology";
import { format, registerTranslations, t } from "../i18n";
import {
  TOPOLOGY_PREVIEW_SCENARIOS,
  createTopologyPreviewScenario,
  previewAssignStation,
  previewCycleRobotState,
  previewKickMember,
  previewSetMemberCount,
  previewTogglePeerTransport,
  type RoomTopologyModel,
  type TopologyPreviewScenarioId,
} from "../roomTopology";

registerTranslations({
  "拓扑可视化模拟预览（隔离数据）": "Topology Visualization Simulation Preview (Isolated Data)",
  "仅展示尚未接入生产协议的未分配圆圈、多系统图标、机器人外侧链路与三路通信状态；不发起真实网络或蓝牙连接，不影响本机机器人控制或急停。":
    "Demonstrates upcoming §2.5 layout fields (unassigned circle, OS glyphs, robot link states, and 3-way transports) using isolated mock data. Makes zero network/Bluetooth calls and does not affect robot control or E-Stop.",
  "退出模拟预览": "Exit Preview",
  "模拟场景": "Simulation Scenario",
  "电脑数量": "Computers",
  "%d 台": "%d DS",
  "6 台全部未分配": "6 Unassigned",
  "6 台部分分配": "6 Partially Assigned",
  "6 台全部分配": "6 Fully Assigned",
  "链路中断与机器人状态": "Link Drops & Robot States",
  "单机建房（未分配）": "1 Host (Unassigned)",
  "普通成员视角": "Member Perspective",
  "急停锁存与过期未知": "E-Stop & Stale States",
  "6 台不同系统电脑沿虚线圆圈排列，房主不默认红 1，展示三路/双路/单路通信与圆外机器人。":
    "6 computers with distinct OS badges around the dashed circle; host is not defaulted to Red 1; shows 1/2/3-way links and outer robots.",
  "部分电脑移入红蓝联盟，其余留在圆圈上，验证跨区域连线与机器人外侧布局。":
    "Some computers assigned to Red/Blue alliances while others stay on the dashed circle.",
  "红 1–3 与蓝 1–3 满员落位，验证 6 车满员时线条、多路图标与文字零遮挡。":
    "All 6 alliance slots occupied (Red 1–3, Blue 1–3) with non-overlapping links and icons.",
  "演示以太网拔线后 Wi-Fi/蓝牙续传、整链中断，以及未连接/连接中/已连接/中断/未知五类机器人状态。":
    "Demonstrates dropped Ethernet with active Wi-Fi/Bluetooth, full link loss, and all five robot link states.",
  "房主刚创建房间时仅本机在圆圈上，不默认占红 1，机器人未连接。":
    "Newly created room with only the host on the dashed circle, not Red 1, and robot disconnected.",
  "非房主只读视角：查看全部电脑、联盟与链路，不可拖拽/修改他人站位或踢人。":
    "Read-only participant view: inspect computers, alliances, and links without host assignment controls.",
  "演示本机急停锁存、已收到远端锁存报告、最后已知状态过期与对端状态未知（不显示未经确认的全场已停止）。":
    "Demonstrates local E-Stop latch, remote latch report received, expired last-known state, and unknown peer status without claiming unconfirmed all-stopped.",
  "重置当前场景": "Reset Scenario",
});

export interface PracticeRoomTopologyPreviewProps {
  initialScenario?: TopologyPreviewScenarioId;
  forcedWidth?: number;
  onClose?: () => void;
}

export function PracticeRoomTopologyPreview({
  initialScenario = "sixAllUnassigned",
  forcedWidth,
  onClose,
}: PracticeRoomTopologyPreviewProps) {
  const [scenarioId, setScenarioId] = useState<TopologyPreviewScenarioId>(initialScenario);
  const [model, setModel] = useState<RoomTopologyModel>(() => createTopologyPreviewScenario(initialScenario));

  const switchScenario = (next: TopologyPreviewScenarioId) => {
    setScenarioId(next);
    setModel(createTopologyPreviewScenario(next));
  };

  const activeMeta = TOPOLOGY_PREVIEW_SCENARIOS.find((s) => s.id === scenarioId);

  return (
    <div className="topo-root" data-testid="room-topology-preview-container">
      <div className="topo-sim-banner" role="note" data-testid="room-topology-preview-banner">
        <div className="room-banner-body">
          <div className="room-banner-title">{t("拓扑可视化模拟预览（隔离数据）")}</div>
          <div className="room-banner-text">
            {t("仅展示尚未接入生产协议的未分配圆圈、多系统图标、机器人外侧链路与三路通信状态；不发起真实网络或蓝牙连接，不影响本机机器人控制或急停。")}
          </div>
        </div>
        {onClose ? (
          <div className="room-banner-actions">
            <button
              type="button"
              className="btn compact"
              data-testid="room-topology-preview-close"
              onClick={onClose}
            >
              {t("退出模拟预览")}
            </button>
          </div>
        ) : null}
      </div>

      <Panel
        title={t("模拟场景")}
        subtitle={activeMeta ? t(activeMeta.description) : undefined}
        trailing={
          <button
            type="button"
            className="btn compact"
            data-testid="topo-preview-reset"
            onClick={() => setModel(createTopologyPreviewScenario(scenarioId))}
          >
            {t("重置当前场景")}
          </button>
        }
      >
        <div className="topo-sim-controls">
          <div className="topo-scenario-pills" role="group" aria-label={t("模拟场景")}>
            {TOPOLOGY_PREVIEW_SCENARIOS.map((sc) => (
              <button
                key={sc.id}
                type="button"
                className="topo-pill-btn"
                aria-pressed={scenarioId === sc.id}
                data-testid={`topo-scenario-${sc.id}`}
                onClick={() => switchScenario(sc.id)}
              >
                {t(sc.label)}
              </button>
            ))}
          </div>

          <div className="topo-scenario-pills" role="group" aria-label={t("电脑数量")} style={{ marginLeft: "auto" }}>
            {[1, 2, 3, 4, 5, 6].map((count) => (
              <button
                key={count}
                type="button"
                className="topo-pill-btn"
                aria-pressed={model.members.length === count}
                data-testid={`topo-count-${count}`}
                onClick={() => setModel((prev) => previewSetMemberCount(prev, count))}
              >
                {format("%d 台", count)}
              </button>
            ))}
          </div>
        </div>

        <PracticeRoomTopology
          model={model}
          forcedWidth={forcedWidth}
          onAssignStation={(memberId, station) =>
            setModel((prev) => previewAssignStation(prev, memberId, station))
          }
          onRequestKick={(member) =>
            setModel((prev) => previewKickMember(prev, member.id))
          }
          onPreviewCycleRobot={(memberId) =>
            setModel((prev) => previewCycleRobotState(prev, memberId))
          }
          onPreviewToggleTransport={(linkId, kind) =>
            setModel((prev) => previewTogglePeerTransport(prev, linkId, kind))
          }
        />
      </Panel>
    </div>
  );
}
