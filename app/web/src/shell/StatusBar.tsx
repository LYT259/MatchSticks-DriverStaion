import { t, format } from "../i18n";
import type { Derived } from "../status";
import type { CoreStatus } from "../core";
import type { Page } from "./Sidebar";

function StatusItem({ label, on, onClick, hint }: { label: string; on: boolean; onClick?: () => void; hint?: string }) {
  const className = `status-item ${on ? "on" : "off"}`;
  const aria = format("%@：%@", label, t(on ? "已检测到" : "未检测到"));
  const body = (
    <>
      <span className="dot" aria-hidden="true" />
      <span>{label}</span>
    </>
  );
  if (onClick) {
    return <button type="button" className={className} onClick={onClick} title={hint} aria-label={aria}>{body}</button>;
  }
  return <div className={className} aria-label={aria}>{body}</div>;
}

/** Top status strip — port of DSStatusBar. */
export function StatusBar({ status, derived, onNavigate }: { status: CoreStatus; derived: Derived; onNavigate: (p: Page) => void }) {
  return (
    <section className="status-bar" aria-label={t("机器人状态")}>
      <div className="robot-status">
        <span className="label">{t("机器人状态")}</span>
        <span className={`value color-${derived.statusTone}`}>
          <span aria-hidden="true">{derived.statusSymbol}</span>
          {derived.statusText}
        </span>
      </div>
      <div className="items">
        <StatusItem label={t("通信")} on={derived.connected} onClick={() => onNavigate("setup")} hint={t("连接")} />
        <StatusItem label={t("程序")} on={derived.connected && (status.robot.hasRobotCode ?? false)} />
        <StatusItem label={t("手柄")} on={status.joystickCount > 0} onClick={() => onNavigate("joysticks")} hint={t("手柄")} />
      </div>
      <div className="vdivider" aria-hidden="true" />
      <div className="battery">
        <span className="label">{t("机器人电池")}</span>
        <span className={`value color-${derived.batteryTone} mono`}>{derived.batteryText}</span>
      </div>
    </section>
  );
}
