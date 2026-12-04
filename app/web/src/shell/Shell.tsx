// App shell — mirrors RootView (sidebar / page title / DSStatusBar / page / SafetyControlBar) plus the
// titlebar controls of WindowChromeControls (mini driver station entry / GitHub Star).
import { useEffect, useState, type ReactNode } from "react";
import { openUrl } from "@tauri-apps/plugin-opener";
import { DSButton, Icon, type IconName } from "../components/ui";
import { core, type CoreStatus } from "../core";
import { t, useLanguage } from "../i18n";
import {
  batteryTone, enableExplanation, formatClock, remoteEstopReported, statusSymbol, toneColor, uiStatus, uiStatusTone,
} from "../presentation";

export type Page = "operation" | "setup" | "usb" | "mac" | "robot" | "camera" | "messages" | "permissions" | "settings";

const PAGES: Record<Page, { title: string; symbol: IconName }> = {
  operation: { title: "驾驶", symbol: "steeringwheel" },
  setup: { title: "连接", symbol: "network" },
  usb: { title: "手柄", symbol: "gamecontroller" },
  mac: { title: "Mac", symbol: "desktopcomputer" },
  robot: { title: "机器人", symbol: "stethoscope" },
  camera: { title: "摄像头", symbol: "video" },
  messages: { title: "控制台", symbol: "terminal" },
  permissions: { title: "权限与帮助", symbol: "questionmark.circle" },
  settings: { title: "设置", symbol: "gearshape" },
};

export function useCoreStatus(): CoreStatus {
  const [status, setStatus] = useState<CoreStatus>(EMPTY_STATUS);
  useEffect(() => {
    const promise = core.onStatus(setStatus);
    return () => { promise.then((unlisten) => unlisten()).catch(() => {}); };
  }, []);
  return status;
}

const EMPTY_STATUS: CoreStatus = {
  commState: "idle", host: null, enabled: false, estopLatched: false, mode: 0, alliance: 0, enableRefused: null,
  watchdogTripped: false, autoDisabledReason: null, lossPercent: null, rttMillis: null, txCount: null, rxCount: null,
  batteryVoltage: null, ramUsedBytes: null, ramTotalBytes: null, diskFreeBytes: null, watchdogFed: null, cpuCores: [],
  canUtilizationPercent: null, canBusOffCount: null, canTxFullCount: null, robot: {}, opModes: [], logs: [], logSeq: 0, gamepads: 0,
};

export function Shell({ page, onNavigate, team, children }: { page: Page; onNavigate: (page: Page) => void; team: number; children: ReactNode }) {
  const status = useCoreStatus();
  useLanguage();
  // ShortcutManager parity: Space = E-Stop, Return = Disable, [ + ] + \ = Enable (three-key chord), Esc + I = E-Stop reset.
  useEffect(() => {
    const down = new Set<string>();
    let armed = false;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.target instanceof HTMLInputElement || event.target instanceof HTMLTextAreaElement || event.target instanceof HTMLSelectElement) return;
      const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
      if (["Space", "Enter", "[", "]", "\\", "Escape", "i", "F1"].includes(key)) event.preventDefault();
      down.add(key);
      if (key === "Space" && !event.repeat) { core.setControl(false, true, status.mode, status.alliance); return; }
      if (key === "Enter" && !event.repeat) { core.setControl(false, false, status.mode, status.alliance); return; }
      if (key === "Escape") { armed = true; setTimeout(() => { armed = false; }, 1500); return; }
      if (key === "i" && armed && !event.repeat) { core.clearEstop(); armed = false; return; }
      if (down.has("[") && down.has("]") && down.has("\\")) {
        core.setControl(true, false, status.mode, status.alliance);
        down.delete("["); down.delete("]"); down.delete("\\");
      }
    };
    const onKeyUp = (event: KeyboardEvent) => { down.delete(event.key.length === 1 ? event.key.toLowerCase() : event.key); };
    const onBlur = () => down.clear();
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("keyup", onKeyUp);
    window.addEventListener("blur", onBlur);
    return () => { window.removeEventListener("keydown", onKeyDown); window.removeEventListener("keyup", onKeyUp); window.removeEventListener("blur", onBlur); };
  }, [status.mode, status.alliance]);

  return (
    <div className="shell">
      <Sidebar page={page} onNavigate={onNavigate} team={team} />
      <div className="shell-divider vertical" />
      <div className="shell-main">
        <div className="window-chrome">
          <DSButton icon="pip" disabled title={t("切换到迷你驾驶台；主窗口将隐藏，关闭迷你窗口即可返回。")}>{t("迷你驾驶台")}</DSButton>
          <DSButton icon="star" color="secondary" title={t("在默认浏览器中打开 MatchSticks Driver Station 的 GitHub 仓库页面")} onClick={() => openUrl("https://github.com/LYT259/MatchSticks-DriverStaion")}>Star</DSButton>
        </div>
        <div className="page-title-row"><h1>{t(PAGES[page].title)}</h1></div>
        <StatusBar status={status} onNavigate={onNavigate} />
        <div className="shell-divider" />
        <main className="page">{children}</main>
        <div className="shell-divider" />
        <SafetyBar status={status} />
      </div>
    </div>
  );
}

function Sidebar({ page, onNavigate, team }: { page: Page; onNavigate: (page: Page) => void; team: number }) {
  const row = (target: Page) => (
    <button className={`nav-row ${page === target ? "selected" : ""}`} onClick={() => onNavigate(target)} aria-current={page === target ? "page" : undefined}>
      <span className="icon"><Icon name={PAGES[target].symbol} size={14} /></span>
      <span>{t(PAGES[target].title)}</span>
    </button>
  );
  return (
    <nav className="sidebar" aria-label={t("主导航")}>
      <div className="sidebar-brand">
        <img src="/app-icon.png" alt="" draggable={false} />
        <div className="name">MatchSticks Driver Station</div>
      </div>
      <div className="nav-group" role="group" aria-label={t("操作")}>
        <div className="group-title">{t("操作")}</div>
        {row("operation")}{row("setup")}{row("usb")}
      </div>
      <div className="nav-group" role="group" aria-label={t("监测")}>
        <div className="group-title">{t("监测")}</div>
        {row("mac")}{row("robot")}{row("camera")}{row("messages")}
      </div>
      <div className="spacer" />
      <div className="bottom-links">{row("settings")}{row("permissions")}</div>
      <div className="rule" />
      <div className="team">
        <span className="number">{team > 0 ? `TEAM ${team}` : t("尚未设置队伍")}</span>
        <span className="note">{t("仅供练习与调试")}</span>
      </div>
    </nav>
  );
}

function StatusBar({ status, onNavigate }: { status: CoreStatus; onNavigate: (page: Page) => void }) {
  const connected = status.commState === "connected";
  const symbol = statusSymbol(status);
  const tone = uiStatusTone(status);
  const battery = batteryTone(status.batteryVoltage, status.robot.brownout === true);
  return (
    <div className="status-bar" role="group" aria-label={t("机器人状态")}>
      <div className="robot">
        <span className="caption">{t("机器人状态")}</span>
        <span className="state" style={{ color: toneColor(tone) }}><Icon name={symbol} size={14} weight="semibold" />{t(uiStatus(status))}</span>
      </div>
      <span className="spacer" />
      <div className="status-items">
        <button className={`status-item ${connected ? "on" : "off"}`} title={t("连接")} aria-label={`${t("通信")}：${connected ? t("已检测到") : t("未检测到")}`} onClick={() => onNavigate("setup")}>
          <Icon name={connected ? "checkmark.circle.fill" : "minus.circle"} size={14} />
          <span className="label">{t("通信")}</span>
        </button>
        <div className={`status-item ${connected && status.robot.hasRobotCode ? "on" : "off"}`} role="img" aria-label={`${t("程序")}：${connected && status.robot.hasRobotCode ? t("已检测到") : t("未检测到")}`}>
          <Icon name={connected && status.robot.hasRobotCode ? "checkmark.circle.fill" : "minus.circle"} size={14} />
          <span className="label">{t("程序")}</span>
        </div>
        <button className={`status-item ${(status.gamepads ?? 0) > 0 ? "on" : "off"}`} title={t("手柄")} aria-label={`${t("手柄")}：${(status.gamepads ?? 0) > 0 ? t("已检测到") : t("未检测到")}`} onClick={() => onNavigate("usb")}>
          <Icon name={(status.gamepads ?? 0) > 0 ? "checkmark.circle.fill" : "minus.circle"} size={14} />
          <span className="label">{t("手柄")}</span>
        </button>
      </div>
      <div className="divider" />
      <div className="battery">
        <span className="caption">{t("机器人电池")}</span>
        <span className={`value ${battery}`}>{connected && status.batteryVoltage !== null ? `${status.batteryVoltage.toFixed(2)} V` : "— V"}</span>
      </div>
    </div>
  );
}

function SafetyBar({ status }: { status: CoreStatus }) {
  const [enabledAt, setEnabledAt] = useState<number | null>(null);
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    if (status.enabled && enabledAt === null) setEnabledAt(Date.now());
    if (!status.enabled && enabledAt !== null) setEnabledAt(null);
  }, [status.enabled, enabledAt]);
  useEffect(() => {
    if (enabledAt === null) return;
    const timer = window.setInterval(() => setNow(Date.now()), 100);
    return () => window.clearInterval(timer);
  }, [enabledAt]);
  const elapsed = enabledAt === null ? 0 : (now - enabledAt) / 1000;
  const explanation = enableExplanation(status);
  const remoteEstop = remoteEstopReported(status);
  const canEnableNow = status.commState === "connected" && !status.watchdogTripped && !status.estopLatched && !remoteEstop && !status.enabled;
  return (
    <div className="safety-bar" role="group" aria-label={t("安全控制")}>
      <div className="row">
        {status.enabled && (
          <div className="elapsed">
            <span className="caption">{t("运行时间")}</span>
            <span className="value mono" style={{ color: toneColor(uiStatusTone(status)) }}>{formatClock(elapsed)}</span>
          </div>
        )}
        <span className="spacer" />
        <DSButton color="success" prominent icon="play.fill" iconSize={17} iconWeight="semibold" className="control" disabled={!canEnableNow}
          title={remoteEstop ? t("机器人仍报告急停，使能不可用；等待复位生效或到驾驶页重启机器人程序。") : t("使能机器人（需已连接且无急停）")}
          onClick={() => core.setControl(true, false, status.mode, status.alliance)}>
          <span className="text"><span>{t("使能")}</span><span className="hint">[ + ] + \</span></span>
        </DSButton>
        <DSButton icon="stop.fill" iconSize={17} iconWeight="semibold" className="control" onClick={() => core.setControl(false, false, status.mode, status.alliance)}>
          <span className="text"><span>{t("失能")}</span><span className="hint">Return</span></span>
        </DSButton>
        <div className="divider" />
        <DSButton color="danger" prominent icon="exclamationmark.octagon.fill" iconSize={17} iconWeight="semibold" className="control" disabled={status.estopLatched}
          onClick={() => core.setControl(false, true, status.mode, status.alliance)}>
          <span className="text"><span>{status.estopLatched ? t("急停已锁定") : t("急停")}</span><span className="hint">Space</span></span>
        </DSButton>
      </div>
      {(explanation !== "" || status.estopLatched) && (
        <div className="explanation">
          <span>{t(explanation)}</span>
          {status.estopLatched && <DSButton title={t("请求重启机器人程序以解除急停锁存。快捷键：Esc + I。")} onClick={() => core.clearEstop()}>{t("复位急停")}</DSButton>}
          <span className="spacer" />
        </div>
      )}
    </div>
  );
}
