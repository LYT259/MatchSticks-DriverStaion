import { Symbol } from "../symbols/Symbol";
import { t } from "../i18n";
import { core, type CoreStatus } from "../core";
import type { Derived } from "../status";
import { formatElapsed, useElapsed } from "../hooks";
import type { Page } from "./Sidebar";

const ENABLE_HINT = "[ + ] + \\";

function Control({ tone, symbol, title, hint, tooltip, disabled, onClick, testId }: {
  tone?: "success" | "danger"; symbol: string; title: string; hint?: string; tooltip?: string;
  disabled?: boolean; onClick: () => void; testId: string;
}) {
  const className = ["control", "prominent", tone ?? ""].filter(Boolean).join(" ");
  return (
    <button type="button" className={className} disabled={disabled} onClick={onClick} data-testid={testId} title={tooltip}>
      <span className="control-icon"><Symbol name={symbol} size={17} weight="semibold" /></span>
      <span className="control-text">
        <span className="control-title">{title}</span>
        {hint ? <span className="control-hint">{hint}</span> : null}
      </span>
    </button>
  );
}

/** SafetyControlBar — enable / disable / emergency stop, on every page. */
export function SafetyBar({ status, derived, onNavigate, currentPage }: {
  status: CoreStatus; derived: Derived; onNavigate?: (page: Page) => void; currentPage?: Page;
}) {
  const elapsed = useElapsed(status.enabled);
  const send = (action: () => Promise<number>) => { action().catch(() => undefined); };
  const showPermissionsAction = Boolean(onNavigate) && currentPage !== "permissions" && status.enableRefusal === "globalStopUnavailable";
  const showRoomAction = Boolean(onNavigate) && currentPage !== "room" && (status.enableRefusal === "roomReady" || status.enableRefusal === "roomMatchActive");
  const resetTooltip = derived.showShortcutHints
    ? t("先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。快捷键：Esc + I。")
    : t("先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。");
  const showAlerts = status.stopGateExempt || status.lifecycleMonitor === "unavailable";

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
        <Control tone="success" symbol="play.fill" title={t("使能")}
          hint={derived.showShortcutHints ? ENABLE_HINT : undefined} testId="enable"
          tooltip={derived.enableActionExplanation}
          disabled={!derived.canEnable}
          onClick={() => send(() => core.setControl(true, false, status.mode, status.alliance))} />
        <Control symbol="stop.fill" title={t("失能")}
          hint={derived.showShortcutHints ? "Return" : undefined} testId="disable"
          tooltip={t("失能机器人")}
          onClick={() => send(() => core.triggerDisable())} />
        <div className="safety-divider" />
        <Control tone="danger" symbol="exclamationmark.octagon.fill" testId="estop"
          title={status.estopLatched ? t("急停已锁定") : t("急停")}
          hint={derived.showShortcutHints ? "Space" : undefined}
          tooltip={status.estopLatched ? t("急停已锁定；请使用旁边的「复位急停」。") : t("急停。已连接时随时生效。")}
          disabled={status.estopLatched}
          onClick={() => { if (!status.estopLatched) send(() => core.setControl(false, true, status.mode, status.alliance)); }} />
      </div>
      {derived.explanation || status.estopLatched || showPermissionsAction || showRoomAction ? (
        <div className="safety-explain">
          <span>{derived.explanation}</span>
          {showPermissionsAction && onNavigate ? (
            <button type="button" className="btn" data-testid="open-permissions" onClick={() => onNavigate("permissions")}>
              {t("权限与帮助")}
            </button>
          ) : null}
          {showRoomAction && onNavigate ? (
            <button type="button" className="btn" data-testid="open-room" onClick={() => onNavigate("room")}>
              {t("前往联机练习赛")}
            </button>
          ) : null}
          {status.estopLatched ? (
            <button type="button" className="btn" data-testid="reset-estop" onClick={() => send(() => core.clearEstop())}
              title={resetTooltip}>{t("复位急停")}</button>
          ) : null}
          <span className="grow" />
        </div>
      ) : null}
      {showAlerts ? (
        <div className="safety-alerts">
          {status.stopGateExempt ? (
            <div className="safety-alert tone-warning" data-testid="stop-gate-exempt-notice">
              <span className="badge tone-warning">
                <Symbol name="info.circle" size={11} weight="medium" />
                {t("回环探针豁免中")}
              </span>
              <span>{t("当前处于回环探针会话，已豁免全局停机门禁（仅限本机模拟器）。")}</span>
            </div>
          ) : null}
          {status.lifecycleMonitor === "unavailable" ? (
            <div className="safety-alert tone-warning with-symbol" data-testid="lifecycle-warning">
              <Symbol name="exclamationmark.triangle.fill" size={11} weight="medium" />
              <span>{t("系统生命周期监视不可用：睡眠 / 锁屏不会自动失能。")}</span>
            </div>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}
