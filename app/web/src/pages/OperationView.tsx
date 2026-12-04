// OperationView — mirrors Views/OperationView.swift. The practice controls and the timeline editor
// arrive with the practice sequencer (next slice); the panels are laid out as the SwiftUI app has them.
import { useState } from "react";
import { ConfirmDialog, DSButton, DSPanel, DSSegmented, Icon, type IconName } from "../components/ui";
import { core, type CoreStatus } from "../core";
import { t } from "../i18n";
import { useCoreStatus } from "../shell/Shell";
import { ALLIANCE_NAMES } from "../presentation";

const MODES: { value: number; title: string; symbol: IconName }[] = [
  { value: 0, title: "遥控", symbol: "gamecontroller" },
  { value: 1, title: "自动", symbol: "point.topleft.down.to.point.bottomright.curvepath" },
  { value: 2, title: "测试", symbol: "wrench.and.screwdriver" },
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
          <DSPanel title={t("驾驶模式")}>
            <div className={`mode-list ${status.enabled ? "disabled" : ""}`} role="radiogroup" aria-label={t("驾驶模式")}>
              {MODES.map((mode) => {
                const selected = status.mode === mode.value;
                return (
                  <button key={mode.value} role="radio" aria-checked={selected} aria-label={t(mode.title)} className={`mode-row ${selected ? "selected" : ""}`} onClick={() => setControl(status.enabled, false, mode.value, status.alliance)}>
                    <span className="icon"><Icon name={mode.symbol} size={19} /></span>
                    <span className="title">{t(mode.title)}</span>
                    <span className="check"><Icon name={selected ? "checkmark.circle.fill" : "circle"} size={13} /></span>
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
          <DSPanel title={t("联盟站位")}>
            <div className="alliance-groups">
              <AllianceGroup title={t("蓝方")} tint="var(--alliance-blue)" className="blue" stations={[3, 4, 5]} status={status} setControl={setControl} />
              <AllianceGroup title={t("红方")} tint="var(--alliance-red)" className="red" stations={[0, 1, 2]} status={status} setControl={setControl} />
            </div>
          </DSPanel>
          <DSPanel title={t("机器人维护")} subtitle={t("重启会中断控制。请先确认机器人已失能。")}>
            <div className="maintenance">
              <div className="row">
                <DSButton icon="arrow.clockwise" disabled={!connected} onClick={() => setConfirmRestart(true)}>{t("重启机器人程序")}</DSButton>
                <DSButton icon="power" disabled={!connected} onClick={() => setConfirmReboot(true)}>{t("重启控制器")}</DSButton>
              </div>
            </div>
          </DSPanel>
        </div>
        <div className="operation-col practice-col">
          <DSPanel title={t("练习赛")}>
            <div className="duration-cards">
              <div className="duration-card navy"><span className="title">{t("自动阶段")}</span><span className="value">—</span></div>
              <div className="duration-card blue"><span className="title">Teleop</span><span className="value">—</span></div>
            </div>
            <DSButton icon="play.circle" disabled>{t("开始练习赛")}</DSButton>
          </DSPanel>
        </div>
      </div>
      <DSPanel title={t("比赛时间线")} trailing={<DSButton>{t("应用官方时序")}</DSButton>} />
      {confirmReboot && <ConfirmDialog title={t("确认重启机器人控制器？")} message={t("机器人将暂时断开连接。请确认当前已失能。")} confirmLabel={t("重启控制器")} cancelLabel={t("取消")} onConfirm={() => { setConfirmReboot(false); core.request(true, false); }} onCancel={() => setConfirmReboot(false)} />}
      {confirmRestart && <ConfirmDialog title={t("确认重启机器人程序？")} message={t("重启会中断当前程序。请先确认机器人已失能。")} confirmLabel={t("重启程序")} cancelLabel={t("取消")} onConfirm={() => { setConfirmRestart(false); core.request(false, true); }} onCancel={() => setConfirmRestart(false)} />}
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
        options={stations.map((station) => ({ value: station, label: t(ALLIANCE_NAMES[station]) }))}
        onChange={(alliance) => setControl(status.enabled, false, status.mode, alliance)} />
    </div>
  );
}

function OpModePicker({ status }: { status: CoreStatus }) {
  const options = [{ value: 0, label: t("选择程序") }, ...status.opModes.map((op) => ({ value: Number(op.hash ?? 0), label: `${op.group ?? ""} · ${op.name ?? ""}` }))];
  return (
    <div className="ds-field" style={{ flexDirection: "column", alignItems: "stretch", gap: 8 }}>
      <span style={{ fontSize: 13, fontWeight: 600 }}>{t("SystemCore 程序")}</span>
      <select className="ds-select" aria-label="OpMode" value={0} onChange={() => {}} disabled title={t("选择程序")}>
        {options.map((option, index) => <option key={index} value={option.value}>{option.label}</option>)}
      </select>
    </div>
  );
}
