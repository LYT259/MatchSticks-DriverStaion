import { useState } from "react";
import { t, registerTranslations } from "../i18n";
import { core } from "../core";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { Segmented } from "../components/Segmented";
import { isReferenceMode } from "../reference";
import { parseTarget, useConnection, type ConnectionDraft } from "../connection";
import type { PageProps } from "./types";
import "./Setup.css";

registerTranslations({
  "连接机器人": "Connect to Robot", "已连接": "Connected", "正在寻找机器人": "Looking for the robot", "尚未连接": "Not Connected",
  "重新扫描手柄": "Rescan Joysticks", "机器人类型": "Robot Type", "SystemCore · 实验性": "SystemCore · Experimental",
  "队伍号或 IP 地址": "Team Number or IP Address", "例如 1234 或 10.12.34.2": "e.g. 1234 or 10.12.34.2",
  "Radio IP（可选）": "Radio IP (optional)", "留空自动：10.T.E.1": "Leave blank for auto: 10.T.E.1",
  "Cudy TR1200 教程配置时留空 Radio IP：自动探测 10.T.E.1，roboRIO 由 IP/MAC binding 使用 10.T.E.2。":
    "For the Cudy TR1200 tutorial leave Radio IP blank: 10.T.E.1 is probed automatically, the roboRIO uses 10.T.E.2 via IP/MAC binding.",
  "请输入非负队伍号或有效的 IPv4 地址；队伍号 0 表示仅 USB。": "Enter a non-negative team number or a valid IPv4 address; team 0 means USB only.",
  "请输入有效的 Radio IPv4 地址，或留空使用队号自动探测。": "Enter a valid radio IPv4 address, or leave it blank to probe by team number.",
  "先失能并结束练习，再更改连接目标。": "Disable and end practice before changing the connection target.",
  "尚未应用；修改会保留到应用或还原": "Not applied yet; edits are kept until you apply or revert",
  "还原": "Revert", "应用连接设置": "Apply Connection Settings", "已应用连接设置，正在寻找机器人。": "Connection settings applied, looking for the robot.",
  "没有机器人？先试用模拟器": "No robot? Try the simulator", "本机模拟器正在运行": "Local simulator is running",
  "试用连接、控制和状态反馈": "Try connecting, controlling and status feedback", "停止模拟器": "Stop Simulator", "启动模拟器": "Start Simulator",
  "模拟器已停止。": "Simulator stopped.", "无法定位模拟器，请检查应用是否完整。": "Cannot locate the simulator; check that the app is complete.",
  "当前应用未包含模拟器。请使用包含 MatchSticksDriverStaionSim 的完整应用。":
    "This build does not include the simulator. Use the full app that bundles MatchSticksDriverStaionSim.",
  "模拟器启动失败，连接设置未更改。": "The simulator failed to start; connection settings were not changed.",
  "模拟器已启动，连接目标已切换为本机。": "Simulator started; the connection target now points at this computer.",
  "仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。": "Practice and testing only; third-party driver stations are not for official competitions.",
  "操作结果：%@": "Result: %@",
  "操作失败": "Operation failed",
});

const RADIO_KEY = "matchsticks.driverStaion.radioIP";

function loadRadioIP(): string { try { return localStorage.getItem(RADIO_KEY) ?? ""; } catch { return ""; } }

/** Connection page — port of SetupView. */
export function SetupPage({ status, derived, onNavigate }: PageProps) {
  const connection = useConnection();
  const reference = isReferenceMode();
  // In reference captures the draft mirrors the model (team number), like `draft.load(from:)`.
  const [refDraft, setRefDraft] = useState<ConnectionDraft>(() => ({ targetText: String(status.team), protocolKind: 0 }));
  const draft = reference ? refDraft : connection.draft;
  const [radioIP, setRadioIP] = useState(loadRadioIP);
  const [message, setMessage] = useState("");
  const [simRunning, setSimRunning] = useState(false);

  const connected = status.commState === "connected";
  const locked = derived.configLocked || (connected && derived.robotEnabled);
  const parsed = parseTarget(draft.targetText);
  const radioTrimmed = radioIP.trim();
  const radioValid = radioTrimmed === "" || parseTarget(radioTrimmed)?.kind === "manual";
  const validation = parsed === null
    ? t("请输入非负队伍号或有效的 IPv4 地址；队伍号 0 表示仅 USB。")
    : !radioValid ? t("请输入有效的 Radio IPv4 地址，或留空使用队号自动探测。") : null;
  const applied = connection.applied;
  const radioDirty = radioTrimmed !== loadRadioIP().trim();
  const draftDirty = !applied || draft.targetText !== applied.targetText || draft.protocolKind !== applied.protocolKind || radioDirty;
  const hasChanges = reference ? false : draftDirty;
  const connectionStatus = connected ? t("已连接") : status.commState === "searching" ? t("正在寻找机器人") : t("尚未连接");

  const edit = (next: ConnectionDraft) => {
    if (reference) setRefDraft(next);
    else connection.setDraft(next);
    setMessage("");
  };
  const reset = () => {
    if (reference) setRefDraft({ targetText: String(status.team), protocolKind: 0 });
    else connection.revert();
    setRadioIP(reference ? "" : loadRadioIP());
    setMessage("");
  };
  const apply = async () => {
    if (locked || !parsed || !radioValid) return;
    try { localStorage.setItem(RADIO_KEY, radioTrimmed); } catch { /* storage unavailable */ }
    if (!reference) {
      const rc = await connection.apply(draft);
      if (rc !== null) { setMessage(`${t("操作失败")} (${rc})`); return; }
    }
    setMessage(t("已应用连接设置，正在寻找机器人。"));
  };
  const launchSim = () => {
    // The bundled MatchSticksDriverStaionSim is launched by the SwiftUI app next to its own executable;
    // the Tauri shell has no command for it yet, so report instead of pretending.
    setSimRunning(false);
    setMessage(t("当前应用未包含模拟器。请使用包含 MatchSticksDriverStaionSim 的完整应用。"));
  };

  return (
    <div className="scroll-page setup">
      <Panel title={t("连接机器人")}>
        <div className="setup-status-row">
          <span className={`badge ${connected ? "green" : "secondary"}`}>
            <Symbol name={connected ? "checkmark.circle.fill" : "network"} size={11} weight="medium" />
            {connectionStatus}
          </span>
          {connected ? <span className="callout mono secondary">{status.host ?? ""}</span> : null}
          <span className="grow" />
          <button type="button" className="btn" onClick={() => { core.refresh().catch(() => undefined); }}>{t("重新扫描手柄")}</button>
        </div>
        <label className="setup-field">
          <span className="callout w-medium">{t("机器人类型")}</span>
          <Segmented label={t("机器人类型")} value={draft.protocolKind} disabled={locked}
            options={[{ value: 0, label: "roboRIO 1.0 / 2.0" }, { value: 1, label: t("SystemCore · 实验性") }]}
            onChange={(protocolKind) => edit({ ...draft, protocolKind })} />
        </label>
        <label className="setup-field">
          <span className="callout w-medium">{t("队伍号或 IP 地址")}</span>
          <input className="text-field mono" data-testid="setup-target" value={draft.targetText} disabled={locked} placeholder={t("例如 1234 或 10.12.34.2")}
            aria-label={t("队伍号或 IP 地址")} onChange={(e) => edit({ ...draft, targetText: e.target.value })} />
        </label>
        <div className="setup-field radio">
          <label className="setup-field-label callout w-medium" htmlFor="setup-radio-ip">{t("Radio IP（可选）")}</label>
          <input id="setup-radio-ip" className="text-field mono" value={radioIP} disabled={locked} placeholder={t("留空自动：10.T.E.1")}
            onChange={(e) => { setRadioIP(e.target.value); setMessage(""); }} />
          <span className="footnote secondary">{t("Cudy TR1200 教程配置时留空 Radio IP：自动探测 10.T.E.1，roboRIO 由 IP/MAC binding 使用 10.T.E.2。")}</span>
        </div>
        {validation ? (
          <div className="callout warning-text"><Symbol name="exclamationmark.circle" size={12} />{validation}</div>
        ) : null}
        <div className="panel-divider" />
        <div className="setup-actions">
          {locked ? (
            <span className="callout secondary with-symbol" data-testid={derived.roomControlsLocked ? "setup-room-lock" : "setup-lock"}>
              <Symbol name="lock.fill" size={12} />
              {derived.roomControlsLocked ? t("联机赛进行中，无法更改连接目标。") : t("先失能并结束练习，再更改连接目标。")}
            </span>
          ) : hasChanges ? <span className="callout secondary">{t("尚未应用；修改会保留到应用或还原")}</span> : null}
          {derived.roomControlsLocked && onNavigate ? (
            <button type="button" className="btn" data-testid="setup-open-room" onClick={() => onNavigate("room")}>{t("前往联机练习赛")}</button>
          ) : null}
          <span className="grow" />
          {hasChanges ? <button type="button" className="btn" onClick={reset}>{t("还原")}</button> : null}
          <button type="button" className="btn tinted" data-testid="setup-apply" disabled={!hasChanges || validation !== null || locked} onClick={apply}>{t("应用连接设置")}</button>
        </div>
        {message ? <div className="caption secondary">{message}</div> : null}
      </Panel>
      <Panel title={t("没有机器人？先试用模拟器")}>
        <div className="setup-sim-row">
          <span className="sim-icon"><Symbol name="desktopcomputer" size={26} weight="light" /></span>
          <span className="callout w-medium">{simRunning ? t("本机模拟器正在运行") : t("试用连接、控制和状态反馈")}</span>
          <span className="grow" />
          <button type="button" className="btn" disabled={locked} onClick={launchSim}>{t("启动模拟器")}</button>
        </div>
      </Panel>
      <div className="footnote secondary setup-footnote with-symbol"><Symbol name="flag.2.crossed" size={10} />{t("仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。")}</div>
    </div>
  );
}
