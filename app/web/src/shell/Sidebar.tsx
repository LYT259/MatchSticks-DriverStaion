import type { ReactNode } from "react";
import { t } from "../i18n";

export type Page = "operation" | "setup" | "joysticks" | "mac" | "robot" | "camera" | "messages" | "permissions" | "settings";

const PAGES: { id: Page; title: string; icon: ReactNode }[] = [
  { id: "operation", title: t("驾驶"), icon: <IconSteering /> },
  { id: "setup", title: t("连接"), icon: <IconNetwork /> },
  { id: "joysticks", title: t("手柄"), icon: <IconGamepad /> },
  { id: "mac", title: t("Mac"), icon: <IconDesktop /> },
  { id: "robot", title: t("机器人"), icon: <IconStethoscope /> },
  { id: "camera", title: t("摄像头"), icon: <IconVideo /> },
  { id: "messages", title: t("控制台"), icon: <IconTerminal /> },
  { id: "permissions", title: t("权限与帮助"), icon: <IconHelp /> },
  { id: "settings", title: t("设置"), icon: <IconGear /> },
];

const ICON = { width: 17, height: 17, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", strokeWidth: 1.8, strokeLinecap: "round" as const, strokeLinejoin: "round" as const };
function IconSteering() { return <svg {...ICON}><circle cx="12" cy="12" r="9" /><circle cx="12" cy="12" r="3" /><path d="M3.5 10.5c3-1.5 6-2 8.5-2s5.5.5 8.5 2M12 15v6" /></svg>; }
function IconNetwork() { return <svg {...ICON}><circle cx="12" cy="12" r="2.5" /><path d="M12 9.5V5M8 14l-4 3M16 14l4 3" /></svg>; }
function IconGamepad() { return <svg {...ICON}><path d="M7 8h10a4 4 0 0 1 4 4v2a3 3 0 0 1-5.5 1.7L14 14h-4l-1.5 1.7A3 3 0 0 1 3 14v-2a4 4 0 0 1 4-4Z" /><path d="M8 11v2M7 12h2M16 11.5h.01M18 13h.01" /></svg>; }
function IconDesktop() { return <svg {...ICON}><rect x="3" y="4" width="18" height="12" rx="2" /><path d="M8 20h8M12 16v4" /></svg>; }
function IconStethoscope() { return <svg {...ICON}><path d="M5 4v5a4 4 0 0 0 8 0V4M4 4h2M12 4h2M9 13v3a4 4 0 0 0 8 0v-2" /><circle cx="17" cy="12" r="2" /></svg>; }
function IconVideo() { return <svg {...ICON}><rect x="3" y="6" width="13" height="12" rx="2" /><path d="M16 10l5-3v10l-5-3" /></svg>; }
function IconTerminal() { return <svg {...ICON}><rect x="3" y="4" width="18" height="16" rx="2" /><path d="M7 9l3 3-3 3M12 15h5" /></svg>; }
function IconHelp() { return <svg {...ICON}><circle cx="12" cy="12" r="9" /><path d="M9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.7.3-1 .9-1 1.7M12 17h.01" /></svg>; }
function IconGear() { return <svg {...ICON}><circle cx="12" cy="12" r="3" /><path d="M12 2.5v3M12 18.5v3M4.2 4.2l2.1 2.1M17.7 17.7l2.1 2.1M2.5 12h3M18.5 12h3M4.2 19.8l2.1-2.1M17.7 6.3l2.1-2.1" /></svg>; }

function NavRow({ page, current, onSelect }: { page: (typeof PAGES)[number]; current: Page; onSelect: (p: Page) => void }) {
  return (
    <button type="button" className="nav-row" aria-current={current === page.id ? "page" : undefined} onClick={() => onSelect(page.id)}>
      {page.icon}
      <span>{page.title}</span>
    </button>
  );
}

export function pageTitle(page: Page): string {
  return PAGES.find((p) => p.id === page)?.title ?? "";
}

export function Sidebar({ current, onSelect, team }: { current: Page; onSelect: (p: Page) => void; team: number }) {
  const by = (id: Page) => PAGES.find((p) => p.id === id)!;
  return (
    <nav className="sidebar" aria-label={t("操作")}>
      <div className="brand">
        <img src="/app-icon.png" alt="" />
        <h1>MatchSticks Driver Station</h1>
      </div>
      <div className="nav-group">
        <h2>{t("操作")}</h2>
        <NavRow page={by("operation")} current={current} onSelect={onSelect} />
        <NavRow page={by("setup")} current={current} onSelect={onSelect} />
        <NavRow page={by("joysticks")} current={current} onSelect={onSelect} />
      </div>
      <div className="nav-group">
        <h2>{t("监测")}</h2>
        <NavRow page={by("mac")} current={current} onSelect={onSelect} />
        <NavRow page={by("robot")} current={current} onSelect={onSelect} />
        <NavRow page={by("camera")} current={current} onSelect={onSelect} />
        <NavRow page={by("messages")} current={current} onSelect={onSelect} />
      </div>
      <div className="spacer" />
      <div className="bottom">
        <NavRow page={by("settings")} current={current} onSelect={onSelect} />
        <NavRow page={by("permissions")} current={current} onSelect={onSelect} />
      </div>
      <hr />
      <div className="team">
        {team > 0 ? `TEAM ${team}` : t("尚未设置队伍")}
        <small>{t("仅供练习与调试")}</small>
      </div>
    </nav>
  );
}
