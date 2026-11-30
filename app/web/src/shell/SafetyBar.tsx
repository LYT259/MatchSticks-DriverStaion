import { t } from "../i18n";
import { core, type CoreStatus } from "../core";
import type { Derived } from "../status";
import { formatElapsed, useElapsed } from "../hooks";

function Control({ tone, symbol, title, hint, disabled, onClick, testId }: {
  tone: "plain" | "success" | "danger"; symbol: string; title: string; hint: string; disabled?: boolean; onClick: () => void; testId: string;
}) {
  const className = `control prominent ${tone === "plain" ? "" : tone}`.trim();
  return (
    <button type="button" className={className} disabled={disabled} onClick={onClick} data-testid={testId}>
      <span className="symbol" aria-hidden="true">{symbol}</span>
      <span className="text">
        <span className="title">{title}</span>
        <span className="hint">{hint}</span>
      </span>
    </button>
  );
}

/** Persistent safety controls at the bottom of every page — port of SafetyControlBar. */
export function SafetyBar({ status, derived }: { status: CoreStatus; derived: Derived }) {
  const elapsed = useElapsed(status.enabled);
  const send = (action: () => Promise<number>) => { action().catch(() => undefined); };
  return (
    <section className="safety" aria-label={t("安全控制")}>
      <div className="row">
        {status.enabled ? (
          <div className="elapsed">
            <span className="label">{t("运行时间")}</span>
            <span className={`value color-${derived.statusTone} mono`}>{formatElapsed(elapsed)}</span>
          </div>
        ) : null}
        <span className="grow" />
        <Control tone="success" symbol="▶" title={t("使能")} hint="[ + ] + \" testId="enable"
          disabled={!derived.canEnable}
          onClick={() => send(() => core.setControl(true, false, status.mode, status.alliance))} />
        <Control tone="plain" symbol="■" title={t("失能")} hint="Return" testId="disable"
          onClick={() => send(() => core.setControl(false, false, status.mode, status.alliance))} />
        <span className="vdivider" aria-hidden="true" />
        <Control tone="danger" symbol="⛔" title={status.estopLatched ? t("急停已锁定") : t("急停")} hint="Space" testId="estop"
          disabled={status.estopLatched}
          onClick={() => send(() => core.setControl(false, true, status.mode, status.alliance))} />
      </div>
      {derived.explanation || status.estopLatched ? (
        <div className="explain">
          <span className={derived.statusTone === "danger" ? "danger" : ""}>{derived.explanation}</span>
          {status.estopLatched ? (
            <button type="button" className="link" onClick={() => send(() => core.clearEstop())}>{t("复位急停")}</button>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}
