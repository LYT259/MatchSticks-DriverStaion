import { Symbol } from "../symbols/Symbol";
import { t } from "../i18n";
import { isMacOS, type PlatformEnv } from "../platform";
import type { RoomStatus } from "../room";
import { deriveAINavIndicator, type AIHostStateView } from "../ai";
import iconDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-day.png";
import iconNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-night.png";
import iconMonoDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-mono-day.png";
import iconMonoNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-mono-night.png";
import wirelessDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/wireless-day.png";
import wirelessNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/wireless-night.png";
import wirelessMonoDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/wireless-mono-day.png";
import wirelessMonoNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/wireless-mono-night.png";

export type Page = "operation" | "room" | "ai" | "setup" | "joysticks" | "mac" | "robot" | "camera" | "messages" | "permissions" | "settings";
export type IconStyle = "color" | "monochrome";

/** Platform-aware host monitoring navigation title: "Mac" on macOS/reference mode, "本机" / "Host" on Windows & Linux. */
export function hostNavigationLabel(platformEnv?: PlatformEnv): string {
  return isMacOS(platformEnv) ? t("Mac") : t("本机", "nav");
}

// RootView.Page: title and SF Symbol per page. Titles are resolved at render time so a language
// switch (or the reference mode pin) applies everywhere.
const PAGES: { id: Page; title: (platformEnv?: PlatformEnv) => string; symbol: string }[] = [
  { id: "operation", title: () => t("驾驶"), symbol: "steeringwheel" },
  { id: "room", title: () => t("联机练习赛"), symbol: "person.3" },
  { id: "ai", title: () => t("AI 控制与权限"), symbol: "cpu" },
  { id: "setup", title: () => t("连接"), symbol: "network" },
  { id: "joysticks", title: () => t("手柄"), symbol: "gamecontroller" },
  { id: "mac", title: (platformEnv) => hostNavigationLabel(platformEnv), symbol: "desktopcomputer" },
  { id: "robot", title: () => t("机器人"), symbol: "stethoscope" },
  { id: "camera", title: () => t("摄像头"), symbol: "video" },
  { id: "messages", title: () => t("控制台"), symbol: "terminal" },
  { id: "permissions", title: () => t("权限与帮助"), symbol: "questionmark.circle" },
  { id: "settings", title: () => t("设置"), symbol: "gearshape" },
];

export function pageTitle(page: Page, platformEnv?: PlatformEnv): string {
  return PAGES.find((p) => p.id === page)?.title(platformEnv) ?? "";
}

export function isMultiplayerSidebarMode(room?: RoomStatus): boolean {
  return Boolean(room && (room.role !== "none" || room.stage !== "idle"));
}

export function resolveSidebarBrandIcon(
  iconStyle: IconStyle = "color",
  systemDark = false,
  multiplayer = false,
): string {
  if (multiplayer) {
    return iconStyle === "monochrome"
      ? (systemDark ? wirelessMonoNight : wirelessMonoDay)
      : (systemDark ? wirelessNight : wirelessDay);
  }
  return iconStyle === "monochrome"
    ? (systemDark ? iconMonoNight : iconMonoDay)
    : (systemDark ? iconNight : iconDay);
}

/** DriverStationBrandView: app icon (style × system appearance, switching to wireless artwork in multiplayer mode). */
export function Brand({ iconStyle = "color", systemDark = false, multiplayer = false }: {
  iconStyle?: IconStyle; systemDark?: boolean; multiplayer?: boolean;
}) {
  const icon = resolveSidebarBrandIcon(iconStyle, systemDark, multiplayer);
  return (
    <div className="brand">
      <img className="brand-icon" src={icon} alt="" data-testid="brand-icon" data-icon-variant={multiplayer ? "wireless" : "default"} />
      <div className="brand-title">MatchSticks Driver Station</div>
    </div>
  );
}

function NavRow({ page, current, onSelect, indicator, platformEnv }: {
  page: (typeof PAGES)[number]; current: Page; onSelect: (p: Page) => void;
  indicator?: "active" | "warning" | "live" | "danger"; platformEnv?: PlatformEnv;
}) {
  const selected = current === page.id;
  return (
    <button type="button" className="nav-row" data-testid={`nav-${page.id}`} aria-current={selected ? "page" : undefined} onClick={() => onSelect(page.id)}>
      <span className="nav-icon"><Symbol name={page.symbol} size={14} /></span>
      <span className="nav-label">{page.title(platformEnv)}</span>
      {indicator ? <span className={`nav-dot ${indicator}`} aria-hidden="true" /> : null}
    </button>
  );
}

function roomNavIndicator(room?: RoomStatus): "active" | "warning" | "live" | undefined {
  if (!room || room.role === "none") return undefined;
  if (room.stage === "hostLost" || room.run.state === "aborted") return "warning";
  if (room.controlsLocked || room.run.state === "armed" || room.run.state === "running") return "live";
  return "active";
}

export function Sidebar({ current, onSelect, team, iconStyle, systemDark, room, ai, platformEnv }: {
  current: Page; onSelect: (p: Page) => void; team: number; iconStyle?: IconStyle; systemDark?: boolean; room?: RoomStatus;
  ai?: Pick<AIHostStateView, "snapshot" | "stale" | "loadError"> &
    Partial<Pick<AIHostStateView, "actionError" | "stopping">>;
  platformEnv?: PlatformEnv;
}) {
  const by = (id: Page) => PAGES.find((p) => p.id === id)!;
  return (
    <nav className="sidebar">
      <div className="sidebar-scroll" data-testid="sidebar-scroll">
        <Brand iconStyle={iconStyle} systemDark={systemDark} multiplayer={isMultiplayerSidebarMode(room)} />
        <div className="nav-group" data-testid="nav-group-operation">
          <h2 className="nav-group-title">{t("操作")}</h2>
          <NavRow page={by("operation")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("setup")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("joysticks")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
        </div>
        <div className="nav-group" data-testid="nav-group-monitoring">
          <h2 className="nav-group-title">{t("监测")}</h2>
          <NavRow page={by("mac")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("robot")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("camera")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("messages")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
        </div>
        <div className="nav-group" data-testid="nav-group-extensions">
          <h2 className="nav-group-title">{t("扩展")}</h2>
          <NavRow page={by("room")} current={current} onSelect={onSelect} indicator={roomNavIndicator(room)} platformEnv={platformEnv} />
          <NavRow page={by("ai")} current={current} onSelect={onSelect} indicator={deriveAINavIndicator(ai)} platformEnv={platformEnv} />
        </div>
        <div className="sidebar-spacer" />
        <div className="sidebar-bottom">
          <NavRow page={by("settings")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
          <NavRow page={by("permissions")} current={current} onSelect={onSelect} platformEnv={platformEnv} />
        </div>
      </div>
      <div className="sidebar-divider" />
      <div className="team" data-testid="sidebar-footer">
        <span>{team > 0 ? `TEAM ${team}` : t("尚未设置队伍")}</span>
        <small>{t("仅供练习与调试")}</small>
      </div>
    </nav>
  );
}
