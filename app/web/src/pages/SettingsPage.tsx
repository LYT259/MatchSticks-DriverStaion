import { useEffect, useRef, useState } from "react";
import { t, registerTranslations } from "../i18n";
import { usePreferences, type Appearance, type IconStyle } from "../preferences";
import { Symbol } from "../symbols/Symbol";
import { Segmented } from "../components/Segmented";
import iconDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-day.png";
import iconNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-night.png";
import iconMonoDay from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-mono-day.png";
import iconMonoNight from "../../../../Sources/MatchSticksDriverStaion/Resources/AppIcons/app-icon-mono-night.png";
import type { PageProps } from "./types";
import "./Settings.css";

registerTranslations({
  "通用": "General", "界面语言": "Interface Language", "跟随系统": "System", "浅色": "Light", "深色": "Dark",
  "外观": "Appearance", "Mini UI 参考": "Mini UI Reference", "比赛年份": "Season Year", "图标样式": "Icon Style",
  "图标外观": "Icon Appearance", "彩色": "Color", "单色": "Monochrome",
  "Dashboard": "Dashboard", "Dashboard 应用": "Dashboard Apps", "启动 Dashboard": "Launch Dashboard",
  "至少选择一个 Dashboard 才能启动": "Select at least one Dashboard to launch", "同时启动所有选中的 Dashboard": "Launch every selected Dashboard",
  "当前 Tauri 壳尚未接入桌面 Dashboard 启动器；请在系统中直接打开所选 Dashboard（%@）。":
    "The Tauri shell does not bundle a desktop Dashboard launcher yet; open the selected Dashboard directly on your system (%@).",
  "软件更新": "Software Update", "更新渠道": "Update Channel", "稳定版": "Stable", "测试版": "Beta",
  "声音": "Sounds", "播放阶段提示音": "Play Phase Sounds", "播放使能/失能音效": "Play Enable/Disable Sounds",
  "比赛信息": "Match Info", "赛事名称": "Event Name", "可选": "Optional", "场次类型": "Match Type",
  "未指定": "Unspecified", "练习": "Practice", "资格赛": "Qualification", "淘汰赛": "Elimination",
  "可选的游戏数据": "Optional game data", "日志与录制": "Logging & Recording", "记录会话日志": "Record Session Log",
  "录制通信数据包": "Record Communication Packets", "诊断数据": "Diagnostics",
  "共享诊断数据，帮助改进软件": "Share diagnostic data to help improve the app",
  "默认关闭。开启后，每次使能结束且网络可用时，自动上传一份连接诊断记录；上不了网就等能上网再发。记录包含队伍号与机器人 IP 地址、连接状态与收发时序，不含手柄输入、机器人程序输出、Game Data 和赛事名称。":
    "Off by default. When enabled, a connection diagnostic record is uploaded after every disable while online, otherwise it waits for connectivity. Records include the team number and robot IP, connection state and packet timing; no joystick input, robot output, Game Data or event name.",
  "这个构建没有配置上传地址，暂时无法共享。": "This build has no upload address configured, so sharing is unavailable.",
  "已上传 %d 份，待发送 %d 份": "%d uploaded, %d pending", "已上传 %d 份，没有待发送的": "%d uploaded, none pending",
  "上传状态": "Upload Status",
});

function IconCards({ kind, style, selection, onSelect }: { kind: "style" | "appearance"; style: IconStyle; selection: string; onSelect: (value: string) => void }) {
  const options = kind === "style" ? ["color", "monochrome"] : ["system", "light", "dark"];
  return (
    <div className="icon-cards">
      {options.map((option) => {
        const selected = selection === option;
        const cardStyle: IconStyle = kind === "style" ? (option as IconStyle) : style;
        const label = option === "color" ? t("彩色") : option === "monochrome" ? t("单色") : option === "system" ? t("跟随系统") : option === "light" ? t("浅色") : t("深色");
        return (
          <button key={option} type="button" className={`icon-card${selected ? " selected" : ""}`} data-testid={`icon-${kind}-${option}`} aria-pressed={selected} onClick={() => onSelect(option)}>
            <span className="icon-stage">
              {kind === "style" || option === "system" ? (
                <span className="icon-pair">
                  <img className="tile a" src={cardStyle === "color" ? iconDay : iconMonoDay} alt="" />
                  <img className="tile b" src={cardStyle === "color" ? iconNight : iconMonoNight} alt="" />
                </span>
              ) : (
                <img className="tile single" src={option === "light" ? (cardStyle === "color" ? iconDay : iconMonoDay) : (cardStyle === "color" ? iconNight : iconMonoNight)} alt="" />
              )}
            </span>
            <span className="icon-label">{label}</span>
          </button>
        );
      })}
    </div>
  );
}

function SelectControl({ label, value, options, width, onChange, testId }: {
  label: string; value: string; options: string[]; width: number; onChange: (value: string) => void; testId?: string;
}) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    if (!open || typeof window === "undefined" || typeof window.addEventListener !== "function") return;
    const onPointerDown = (event: PointerEvent) => {
      if (rootRef.current && !rootRef.current.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        setOpen(false);
        triggerRef.current?.focus();
      }
    };
    window.addEventListener("pointerdown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointerdown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [open]);

  return (
    <div className="select" ref={rootRef} style={{ width }}>
      <button ref={triggerRef} type="button" className="select-trigger" data-testid={testId} aria-label={label} aria-haspopup="listbox" aria-expanded={open} onClick={() => setOpen(!open)}>
        <span>{value}</span>
        <Symbol name="chevron.down" size={9} weight="semibold" />
      </button>
      {open ? (
        <div className="select-popover" role="listbox" aria-label={label} data-testid={testId ? `${testId}-popover` : undefined}>
          {options.map((option) => (
            <button key={option} type="button" className={option === value ? "select-option selected" : "select-option"} role="option" aria-selected={option === value}
              onClick={() => { onChange(option); setOpen(false); triggerRef.current?.focus(); }}>
              <span>{option}</span><span className="grow" />{option === value ? <Symbol name="checkmark" size={12} weight="semibold" /> : <span className="check-space" />}
            </button>
          ))}
        </div>
      ) : null}
    </div>
  );
}

/** Multi-select segmented control matching SwiftUI DSMultiSelectControl. */
function MultiSegmented({ label, options, selected, onToggle }: {
  label: string; options: string[]; selected: string[]; onToggle: (option: string) => void;
}) {
  return (
    <div className="seg" role="group" aria-label={label}>
      {options.map((option) => {
        const active = selected.includes(option);
        return (
          <button
            key={option}
            type="button"
            data-testid={`dashboard-opt-${option.toLowerCase()}`}
            aria-pressed={active}
            onClick={() => onToggle(option)}
          >
            {option}
          </button>
        );
      })}
    </div>
  );
}

function Row({ title, children }: { title: string; children: React.ReactNode }) {
  return <div className="settings-row"><span className="row-title">{title}</span><span className="grow" />{children}</div>;
}
function SubGroup({ title, children }: { title: string; children: React.ReactNode }) {
  return <div className="settings-subgroup"><span className="row-title">{title}</span>{children}</div>;
}
function Group({ title, children }: { title: string; children: React.ReactNode }) {
  return <section className="settings-group"><h2 className="group-title">{title}</h2><div className="settings-card">{children}</div></section>;
}
const Sep = () => <div className="settings-separator" />;

/** Settings page — port of SettingsView with reactive shared preferences (language, appearance, icon style). */
export function SettingsPage(_props: PageProps) {
  const [prefs, update] = usePreferences();
  const [dashboardSelection, setDashboardSelection] = useState<string[]>([]);
  const [dashboardNotice, setDashboardNotice] = useState<string>("");

  const changeLanguage = (value: string) => {
    update("language", value as typeof prefs.language);
  };
  const changeAppearance = (value: string) => {
    update("appearance", value as Appearance);
  };
  const toggleDashboard = (option: string) => {
    setDashboardNotice("");
    setDashboardSelection((previous) => (previous.includes(option) ? previous.filter((v) => v !== option) : [...previous, option]));
  };
  const launchDashboards = () => {
    if (dashboardSelection.length === 0) return;
    setDashboardNotice(t("当前 Tauri 壳尚未接入桌面 Dashboard 启动器；请在系统中直接打开所选 Dashboard（%@）。").replace("%@", dashboardSelection.join(", ")));
  };

  const style = prefs.iconStyle;
  const matchTypes = [t("未指定"), t("练习"), t("资格赛"), t("淘汰赛")];

  return (
    <div className="scroll-page settings">
      <Group title={t("通用")}>
        <Row title={t("界面语言")}>
          <Segmented label={t("界面语言")} value={prefs.language} options={[{ value: "system", label: t("跟随系统") }, { value: "english", label: "English" }, { value: "chinese", label: "简体中文" }]} onChange={changeLanguage} />
        </Row>
        <Sep />
        <Row title={t("外观")}>
          <Segmented label={t("外观")} value={prefs.appearance} options={[{ value: "system", label: t("跟随系统") }, { value: "light", label: t("浅色") }, { value: "dark", label: t("深色") }]} onChange={changeAppearance} />
        </Row>
        <Sep />
        <Row title={t("Mini UI 参考")}>
          <SelectControl testId="select-mini-ref" label={t("Mini UI 参考")} value={prefs.miniReference} options={["FRC Driver Station", "FIRST Driver Station"]} width={220}
            onChange={(value) => update("miniReference", value)} />
        </Row>
        <Sep />
        <Row title={t("比赛年份")}>
          <SelectControl testId="select-season-year" label={t("比赛年份")} value={String(prefs.seasonYear)} options={["2026", "2025", "2024", "2023", "2022"]} width={120}
            onChange={(value) => update("seasonYear", Number(value))} />
        </Row>
        <Sep />
        <SubGroup title={t("图标样式")}>
          <IconCards kind="style" style={style} selection={style} onSelect={(value) => update("iconStyle", value as IconStyle)} />
        </SubGroup>
        <Sep />
        <SubGroup title={t("图标外观")}>
          <IconCards kind="appearance" style={style} selection={prefs.iconAppearance} onSelect={(value) => update("iconAppearance", value as Appearance)} />
        </SubGroup>
      </Group>
      <Group title={t("软件更新")}>
        <Row title={t("更新渠道")}>
          <Segmented label={t("更新渠道")} value={prefs.updateChannel} options={[{ value: "stable", label: t("稳定版") }, { value: "beta", label: t("测试版") }]}
            onChange={(value) => update("updateChannel", value as typeof prefs.updateChannel)} />
        </Row>
      </Group>
      <Group title="Dashboard">
        <Row title={t("Dashboard 应用")}>
          <div className="dashboard-row">
            <div className="dashboard-multi">
              <MultiSegmented
                label={t("Dashboard 应用")}
                selected={dashboardSelection}
                options={["Elastic", "LabVIEW", "Shuffleboard"]}
                onToggle={toggleDashboard}
              />
            </div>
            <button type="button" className="btn" data-testid="launch-dashboard" disabled={dashboardSelection.length === 0}
              onClick={launchDashboards}
              title={dashboardSelection.length === 0 ? t("至少选择一个 Dashboard 才能启动") : t("同时启动所有选中的 Dashboard")}>{t("启动 Dashboard")}</button>
          </div>
        </Row>
        {dashboardNotice ? (
          <>
            <Sep />
            <div className="diagnostics-note" data-testid="dashboard-notice">{dashboardNotice}</div>
          </>
        ) : null}
      </Group>
      <Group title={t("声音")}>
        <Row title={t("播放阶段提示音")}>
          <Toggle checked={prefs.sounds} label={t("播放阶段提示音")} onChange={(value) => update("sounds", value)} />
        </Row>
        <Sep />
        <Row title={t("播放使能/失能音效")}>
          <Toggle checked={prefs.enableSounds} label={t("播放使能/失能音效")} onChange={(value) => update("enableSounds", value)} />
        </Row>
      </Group>
      <Group title={t("比赛信息")}>
        <Row title={t("赛事名称")}>
          <input className="text-field match-field" value={prefs.competition} placeholder={t("可选")} aria-label={t("赛事名称")} onChange={(e) => update("competition", e.target.value)} />
        </Row>
        <Sep />
        <Row title={t("场次类型")}>
          <SelectControl testId="select-match-type" label={t("场次类型")} value={matchTypes[prefs.matchType] ?? matchTypes[0]} options={matchTypes} width={240}
            onChange={(value) => update("matchType", Math.max(0, matchTypes.indexOf(value)))} />
        </Row>
        <Sep />
        <Row title="Game Data">
          <input className="text-field match-field" value={prefs.gameData} placeholder={t("可选的游戏数据")} aria-label="Game Data" onChange={(e) => update("gameData", e.target.value)} />
        </Row>
      </Group>
      <Group title={t("日志与录制")}>
        <Row title={t("记录会话日志")}>
          <Toggle checked={prefs.dslog} label={t("记录会话日志")} onChange={(value) => update("dslog", value)} />
        </Row>
        <Sep />
        <Row title={t("录制通信数据包")}>
          <Toggle checked={prefs.recording} label={t("录制通信数据包")} onChange={(value) => update("recording", value)} />
        </Row>
      </Group>
      <Group title={t("诊断数据")}>
        <Row title={t("共享诊断数据，帮助改进软件")}>
          <Toggle checked={prefs.diagnostics} label={t("共享诊断数据，帮助改进软件")} onChange={(value) => update("diagnostics", value)} />
        </Row>
        <Sep />
        <div className="diagnostics-note">{t("默认关闭。开启后，每次使能结束且网络可用时，自动上传一份连接诊断记录；上不了网就等能上网再发。记录包含队伍号与机器人 IP 地址、连接状态与收发时序，不含手柄输入、机器人程序输出、Game Data 和赛事名称。")}</div>
      </Group>
    </div>
  );
}

/** Small switch, styled after the macOS switch control. */
function Toggle({ checked, label, onChange }: { checked: boolean; label: string; onChange: (value: boolean) => void }) {
  return (
    <button type="button" className={`switch${checked ? " on" : ""}`} role="switch" aria-checked={checked} aria-label={label} onClick={() => onChange(!checked)}>
      <span className="switch-knob" />
    </button>
  );
}
