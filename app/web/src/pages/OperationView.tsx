// OperationView — mirrors Views/OperationView.swift. Practice / timeline panels are present but their
// actions are wired in the next slice (practice sequencer + timing configuration via the FFI).
import { useState } from "react";
import { ConfirmDialog, DSButton, DSPanel, DSSegmented, Icon, type IconName } from "../components/ui";
import { core, type CoreStatus } from "../core";
import { useCoreStatus } from "../shell/Shell";
import { ALLIANCE_NAMES } from "../presentation";

const MODES: { value: number; title: string; symbol: IconName }[] = [
  { value: 0, title: "遥控", symbol: "gamecontroller" },
  { value: 1, title: "自动", symbol: "steeringwheel" },
  { value: 2, title: "测试", symbol: "gearshape" },
];

export function OperationView() {
  const status = useCoreStatus();
  const [confirmReboot, setConfirmReboot] = useState(false);
  const [confirmRestart, setConfirmRestart] = useState(false);
  const setControl = (enabled: boolean, estop: boolean, mode: number, alliance: number) => core.setControl(enabled, estop, mode, alliance);
  const connected = status.commState === "connected";

  return (
    <div className="page-inner">
      <div className="operation-grid">
        <div className="operation-col">
          <DSPanel title="驾驶模式">
            <div className={`mode-list ${status.enabled ? "disabled" : ""}`} role="radiogroup" aria-label="驾驶模式">
              {MODES.map((mode) => {
                const selected = status.mode === mode.value;
                return (
                  <button key={mode.value} role="radio" aria-checked={selected} className={`mode-row ${selected ? "selected" : ""}`} onClick={() => setControl(status.enabled, false, mode.value, status.alliance)}>
                    <span className="icon"><Icon name={mode.symbol} /></span>
                    <span className="title">{mode.title}</span>
                    <span className="check"><Icon name={selected ? "checkmark.circle.fill" : "circle"} /></span>
                  </button>
                );
              })}
            </div>
            {status.opModes.length > 0 && (
              <>
                <div className="shell-divider" />
                <OpModePicker status={status} />
              </>
            )}
          </DSPanel>
          <DSPanel title="联盟站位">
            <div className="alliance-groups">
              <AllianceGroup title="蓝方" tint="var(--alliance-blue)" className="blue" stations={[3, 4, 5]} status={status} setControl={setControl} />
              <AllianceGroup title="红方" tint="var(--alliance-red)" className="red" stations={[0, 1, 2]} status={status} setControl={setControl} />
            </div>
          </DSPanel>
          <DSPanel title="机器人维护" subtitle="重启会中断控制。请先确认机器人已失能。">
            <div className="maintenance">
              <div className="row">
                <DSButton icon="arrow.clockwise" disabled={!connected} onClick={() => setConfirmRestart(true)}>重启机器人程序</DSButton>
                <DSButton icon="power" disabled={!connected} onClick={() => setConfirmReboot(true)}>重启控制器</DSButton>
              </div>
            </div>
          </DSPanel>
        </div>
        <div className="operation-col practice-col">
          <DSPanel title="练习赛">
            <div className="duration-cards">
              <div className="duration-card navy"><span className="title">自动阶段</span><span className="value">—</span></div>
              <div className="duration-card blue"><span className="title">Teleop</span><span className="value">—</span></div>
            </div>
            <span className="pending-note">练习控制（开始 / A-Stop / 进度）与比赛时间线编辑在下一步接入。</span>
            <DSButton icon="play.circle" disabled title="开始练习赛">开始练习赛</DSButton>
          </DSPanel>
        </div>
      </div>
      <DSPanel title="比赛时间线" trailing={<DSButton title="应用官方时序">应用官方时序</DSButton>}>
        <span className="pending-note">时间线编辑器在下一步移植（练习时序配置经 FFI 接入后启用）。</span>
      </DSPanel>
      {confirmReboot && <ConfirmDialog title="确认重启机器人控制器？" message="机器人将暂时断开连接。请确认当前已失能。" confirmLabel="重启控制器" onConfirm={() => { setConfirmReboot(false); core.request(true, false); }} onCancel={() => setConfirmReboot(false)} />}
      {confirmRestart && <ConfirmDialog title="确认重启机器人程序？" message="重启会中断当前程序。请先确认机器人已失能。" confirmLabel="重启程序" onConfirm={() => { setConfirmRestart(false); core.request(false, true); }} onCancel={() => setConfirmRestart(false)} />}
    </div>
  );
}

function AllianceGroup({ title, tint, className, stations, status, setControl }: {
  title: string; tint: string; className: string; stations: number[]; status: CoreStatus; setControl: (enabled: boolean, estop: boolean, mode: number, alliance: number) => void;
}) {
  return (
    <div className={`alliance-group ${className}`}>
      <span className="title">{title}</span>
      <DSSegmented title={title} value={status.alliance} tint={tint}
        options={stations.map((station) => ({ value: station, label: ALLIANCE_NAMES[station] }))}
        onChange={(alliance) => setControl(status.enabled, false, status.mode, alliance)} />
    </div>
  );
}

function OpModePicker({ status }: { status: CoreStatus }) {
  const options = [{ value: 0, label: "选择程序" }, ...status.opModes.map((op) => ({ value: Number(op.hash ?? 0), label: `${op.group ?? ""} · ${op.name ?? ""}` }))];
  return (
    <div className="ds-field" style={{ flexDirection: "column", alignItems: "stretch", gap: 8 }}>
      <span style={{ fontSize: 13, fontWeight: 600 }}>SystemCore 程序</span>
      <select className="ds-select" aria-label="OpMode" value={0} onChange={() => {}} disabled title="OpMode 选择在下一步接入">
        {options.map((option, index) => <option key={index} value={option.value}>{option.label}</option>)}
      </select>
      <span className="pending-note">所选程序将在使能时发送给机器人。</span>
    </div>
  );
}

export function PlaceholderPage({ title }: { title: string }) {
  return (
    <div className="page-inner">
      <div className="ds-panel">
        <div className="placeholder-page">
          <div className="title">{title}</div>
          <div className="detail">此页按现有 SwiftUI 界面逐页移植中，尚未接入。当前原型已可从「连接」页配置并连接机器人。</div>
        </div>
      </div>
    </div>
  );
}
