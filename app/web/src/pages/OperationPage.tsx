import { useState } from "react";
import { t } from "../i18n";
import { core, type CoreStatus } from "../core";
import type { Derived } from "../status";

function Panel({ title, subtitle, children, trailing }: { title: string; subtitle?: string; children: React.ReactNode; trailing?: React.ReactNode }) {
  return (
    <section className="panel">
      <div className="panel-head">
        <div>
          <h2 className="panel-title">{title}</h2>
          {subtitle ? <p className="panel-subtitle">{subtitle}</p> : null}
        </div>
        {trailing}
      </div>
      {children}
    </section>
  );
}

// NIMode raw values (DSCore): teleoperated = 0, test = 1, autonomous = 2. UI order follows OperationView.
const MODES = [
  { mode: 0, title: t("遥控"), symbol: "🎮" },
  { mode: 2, title: t("自动"), symbol: "⤴" },
  { mode: 1, title: t("测试"), symbol: "🔧" },
] as const;

// Labels in AllianceStation raw order: red1..red3 = 0..2, blue1..blue3 = 3..5.
const ALLIANCE_RED = [t("红 1"), t("红 2"), t("红 3")];
const ALLIANCE_BLUE = [t("蓝 1"), t("蓝 2"), t("蓝 3")];

function Segmented<T extends number>({ options, value, color, onChange, label }: {
  options: { value: T; label: string }[]; value: T; color: string; onChange: (v: T) => void; label: string;
}) {
  return (
    <div className="seg" role="group" aria-label={label} style={{ ["--seg-color" as string]: color }}>
      {options.map((o) => (
        <button key={o.value} type="button" aria-pressed={o.value === value} onClick={() => onChange(o.value)}>{o.label}</button>
      ))}
    </div>
  );
}

/** Drive page — port of OperationView (practice match + timeline arrive in later slices). */
export function OperationPage({ status, derived }: { status: CoreStatus; derived: Derived }) {
  const [confirm, setConfirm] = useState<"restart" | "reboot" | null>(null);
  const setMode = (mode: number) => { core.setControl(status.enabled, false, mode, status.alliance).catch(() => undefined); };
  const setAlliance = (alliance: number) => { core.setControl(status.enabled, false, status.mode, alliance).catch(() => undefined); };

  return (
    <div className="operation">
      <div className="columns">
        <div className="column">
          <Panel title={t("驾驶模式")}>
            <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
              {MODES.map((m) => {
                const selected = status.mode === m.mode;
                return (
                  <button key={m.mode} type="button" className="mode-row" aria-pressed={selected} disabled={status.enabled} onClick={() => setMode(m.mode)}>
                    <span className="symbol" aria-hidden="true">{m.symbol}</span>
                    <span className="title">{m.title}</span>
                    <span className="check" aria-hidden="true" />
                  </button>
                );
              })}
            </div>
          </Panel>
          <Panel title={t("联盟站位")}>
            <div className="alliance">
              <div className="group blue">
                <h3>{t("蓝方")}</h3>
                <Segmented label={t("蓝方")} color="var(--alliance-blue)" value={status.alliance}
                  options={ALLIANCE_BLUE.map((label, i) => ({ value: i + 3, label }))} onChange={setAlliance} />
              </div>
              <div className="group red">
                <h3>{t("红方")}</h3>
                <Segmented label={t("红方")} color="var(--alliance-red)" value={status.alliance}
                  options={ALLIANCE_RED.map((label, i) => ({ value: i, label }))} onChange={setAlliance} />
              </div>
            </div>
          </Panel>
          <Panel title={t("机器人维护")} subtitle={t("重启会中断控制。请先确认机器人已失能。")}>
            <div className="actions">
              <button type="button" className="btn" disabled={!derived.connected} onClick={() => setConfirm("restart")}>⟳ {t("重启机器人程序")}</button>
              <button type="button" className="btn" disabled={!derived.connected} onClick={() => setConfirm("reboot")}>⏻ {t("重启控制器")}</button>
            </div>
          </Panel>
        </div>
        <div className="column">
          <Panel title={t("练习赛")}>
            <p className="placeholder">{t("练习赛功能将在后续阶段迁入。")}</p>
          </Panel>
        </div>
      </div>
      <Panel title={t("比赛时间线")}>
        <p className="placeholder">{t("练习赛功能将在后续阶段迁入。")}</p>
      </Panel>
      {confirm ? (
        <div className="confirm-backdrop" role="presentation" onClick={() => setConfirm(null)}>
          <div className="confirm" role="dialog" aria-modal="true" aria-labelledby="confirm-title" onClick={(e) => e.stopPropagation()}>
            <h2 id="confirm-title">{confirm === "restart" ? t("确认重启机器人程序？") : t("确认重启机器人控制器？")}</h2>
            <p>{confirm === "restart" ? t("重启会中断当前程序。请先确认机器人已失能。") : t("机器人将暂时断开连接。请确认当前已失能。")}</p>
            <div className="actions">
              <button type="button" className="btn" onClick={() => setConfirm(null)}>{t("取消")}</button>
              <button type="button" className="btn prominent danger" onClick={() => {
                core.request(confirm === "reboot", confirm === "restart").catch(() => undefined);
                setConfirm(null);
              }}>{confirm === "restart" ? t("重启机器人程序") : t("重启控制器")}</button>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}
