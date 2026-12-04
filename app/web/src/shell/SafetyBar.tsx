import { Symbol } from "../symbols/Symbol";
import { t } from "../i18n";
import { core, type CoreStatus } from "../core";
import type { Derived } from "../status";
import { formatElapsed, useElapsed } from "../hooks";

const ENABLE_HINT = "[ + ] + \\";

function Control({ tone, symbol, title, hint, tooltip, disabled, onClick, testId }: {
  tone?: "success" | "danger"; symbol: string; title: string; hint: string; tooltip?: string;
  disabled?: boolean; onClick: () => void; testId: string;
}) {
  const className = ["control", "prominent", tone ?? ""].filter(Boolean).join(" ");
  return (
    <button type="button" className={className} disabled={disabled} onClick={onClick} data-testid={testId} title={tooltip}>
      <span className="control-icon"><Symbol name={symbol} size={17} weight="semibold" /></span>
      <span className="control-text">
        <span className="control-title">{title}</span>
        <span className="control-hint">{hint}</span>
      </span>
    </button>
  );
}

/** SafetyControlBar — enable / disable / emergency stop, on every page. */
export function SafetyBar({ status, derived }: { status: CoreStatus; derived: Derived }) {
  const elapsed = useElapsed(status.enabled);
  const send = (action: () => Promise<number>) => { action().catch(() => undefined); };
  return (
    <section className="safety">
      <div className="safety-row">
        {status.enabled ? (
          <div className="elapsed">
            <span className="fs11 secondary">{t("运行时间")}</span>
            <span className={`elapsed-value tone-${derived.statusTone}`}>{formatElapsed(elapsed)}</span>
          </div>
        ) : null}
        <span className="safety-spacer" />
        <Control tone="success" symbol="play.fill" title={t("使能")} hint={ENABLE_HINT} testId="enable"
          tooltip={derived.remoteEstopReported ? t("机器人仍报告急停，使能不可用；等待复位生效或到驾驶页重启机器人程序。") : t("使能机器人（需已连接且无急停）")}
          disabled={!derived.canEnable || derived.remoteEstopReported}
          onClick={() => send(() => core.setControl(true, false, status.mode, status.alliance))} />
        <Control symbol="stop.fill" title={t("失能")} hint="Return" testId="disable"
          onClick={() => send(() => core.setControl(false, false, status.mode, status.alliance))} />
        <div className="safety-divider" />
        <Control tone="danger" symbol="exclamationmark.octagon.fill" testId="estop"
          title={status.estopLatched ? t("急停已锁定") : t("急停")} hint="Space"
          disabled={status.estopLatched}
          onClick={() => send(() => core.setControl(false, true, status.mode, status.alliance))} />
      </div>
      {derived.explanation || status.estopLatched ? (
        <div className="safety-explain">
          <span>{derived.explanation}</span>
          {status.estopLatched ? (
            <button type="button" className="btn" onClick={() => send(() => core.clearEstop())}
              title={t("请求重启机器人程序以解除急停锁存。快捷键：Esc + I。")}>{t("复位急停")}</button>
          ) : null}
          <span className="grow" />
        </div>
      ) : null}
    </section>
  );
}
