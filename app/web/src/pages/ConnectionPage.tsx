import { useState } from "react";
import { t } from "../i18n";
import type { CoreStatus } from "../core";
import type { Derived } from "../status";
import { parseTarget, type ConnectionDraft } from "../connection";

function Panel({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <section className="panel">
      <div className="panel-head"><h2 className="panel-title">{title}</h2></div>
      {children}
    </section>
  );
}

function Badge({ text, on }: { text: string; on: boolean }) {
  return <span className={`badge ${on ? "on" : ""}`}>{on ? "✓ " : "ᛒ "}{text}</span>;
}

/** Connection page — port of SetupView (radio IP and the bundled simulator arrive with later slices). */
export function ConnectionPage({ status, draft, onDraftChange, applied, running, onApply, onRevert }: {
  status: CoreStatus; derived: Derived; draft: ConnectionDraft; onDraftChange: (d: ConnectionDraft) => void;
  applied: { targetText: string; protocolKind: number } | null; running: boolean; onApply: () => Promise<string | null>; onRevert: () => void;
}) {
  const [message, setMessage] = useState<string | null>(null);
  const connected = status.commState === "connected";
  const locked = status.enabled;
  const dirty = !applied || draft.targetText !== applied.targetText || draft.protocolKind !== applied.protocolKind;
  const parsed = parseTarget(draft.targetText);
  const validation = parsed === null ? t("请输入非负队伍号或有效的 IPv4 地址；队伍号 0 表示仅 USB。") : null;
  const connectionStatus = connected ? t("已连接") : status.commState === "searching" ? t("正在寻找机器人") : t("尚未连接");

  const apply = async () => {
    const rc = await onApply();
    setMessage(rc === null ? t("已应用连接设置，正在寻找机器人。") : `${t("操作失败")} (${rc})`);
  };

  return (
    <div className="operation">
      <Panel title={t("连接机器人")}>
        <div className="connection-head">
          <Badge text={connectionStatus} on={connected} />
          {connected ? <span className="mono panel-note">{status.host ?? ""}</span> : null}
          <span className="grow" />
          <span className="panel-note">{running ? t("控制环运行中") : t("控制环未启动")}</span>
        </div>
        <label className="field">
          <span className="field-label">{t("机器人类型")}</span>
          <div className="seg" role="group" aria-label={t("机器人类型")}>
            <button type="button" aria-pressed={draft.protocolKind === 0} disabled={locked} onClick={() => onDraftChange({ ...draft, protocolKind: 0 })}>roboRIO 1.0 / 2.0</button>
            <button type="button" aria-pressed={draft.protocolKind === 1} disabled={locked} onClick={() => onDraftChange({ ...draft, protocolKind: 1 })}>{t("SystemCore · 实验性")}</button>
          </div>
        </label>
        <label className="field">
          <span className="field-label">{t("队伍号或 IP 地址")}</span>
          <input className="text mono" value={draft.targetText} disabled={locked} placeholder={t("例如 1234 或 10.12.34.2")}
            onChange={(e) => onDraftChange({ ...draft, targetText: e.target.value })} />
        </label>
        {validation ? <div className="validation">⚠ {validation}</div> : null}
        <hr />
        <div className="connection-actions">
          {locked ? <span className="panel-note">🔒 {t("先失能并结束练习，再更改连接目标。")}</span>
            : dirty ? <span className="panel-note">{t("尚未应用；修改会保留到应用或还原")}</span> : null}
          <span className="grow" />
          {dirty ? <button type="button" className="btn" onClick={onRevert}>{t("还原")}</button> : null}
          <button type="button" className="btn prominent" disabled={!dirty || validation !== null || locked} onClick={apply}>{t("应用连接设置")}</button>
        </div>
        {message ? <div className="panel-note">{message}</div> : null}
      </Panel>
      <Panel title={t("没有机器人？先试用模拟器")}>
        <p className="placeholder">{t("内置模拟器将在后续阶段作为随包组件接入。")}</p>
      </Panel>
      <p className="footnote">⚑ {t("仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。")}</p>
    </div>
  );
}
