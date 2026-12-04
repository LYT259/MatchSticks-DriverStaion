import { Symbol } from "../symbols/Symbol";
import { t, format } from "../i18n";
import type { Derived } from "../status";
import type { CoreStatus } from "../core";
import type { Page } from "./Sidebar";

function StatusItem({ label, active, onClick, hint }: { label: string; active: boolean; onClick?: () => void; hint?: string }) {
  const aria = format("%@：%@", label, t(active ? "已检测到" : "未检测到"));
  const body = (
    <>
      <span className={`status-item-icon ${active ? "on" : "off"}`}><Symbol name={active ? "checkmark.circle.fill" : "minus.circle"} size={14} /></span>
      <span>{label}</span>
    </>
  );
  if (onClick) {
    return <button type="button" className="status-item" onClick={onClick} title={hint} aria-label={aria}>{body}</button>;
  }
  return <div className="status-item" aria-label={aria}>{body}</div>;
}

/** DSStatusBar: robot status, link/program/joystick indicators, battery. */
export function StatusBar({ status, derived, onNavigate }: { status: CoreStatus; derived: Derived; onNavigate: (p: Page) => void }) {
  return (
    <section className="status-bar hairline">
      <div className="robot-status">
        <span className="fs11 secondary">{t("机器人状态")}</span>
        <span className={`status-label tone-${derived.statusTone}`}>
          <Symbol name={derived.statusSymbol} size={14} weight="semibold" />
          <span>{derived.statusText}</span>
        </span>
      </div>
      <div className="status-items">
        <StatusItem label={t("通信")} active={derived.connected} onClick={() => onNavigate("setup")} hint={t("连接")} />
        <StatusItem label={t("程序")} active={derived.connected && (status.robot.hasRobotCode ?? false)} />
        <StatusItem label={t("手柄")} active={status.joystickCount > 0} onClick={() => onNavigate("joysticks")} hint={t("手柄")} />
      </div>
      <div className="status-divider" />
      <div className="battery">
        <span className="fs11 secondary">{t("机器人电池")}</span>
        <span className={`battery-value fs19 w-semibold tabular tone-${derived.batteryTone}`}>{derived.batteryText}</span>
      </div>
    </section>
  );
}
