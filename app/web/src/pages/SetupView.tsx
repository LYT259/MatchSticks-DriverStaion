// SetupView (Connection) — mirrors Views/SetupView.swift: edits stay in a draft until Apply.
import { useState } from "react";
import { DSButton, DSPanel, DSSegmented } from "../components/ui";
import { core } from "../core";
import { useCoreStatus } from "../shell/Shell";
import { t, tf } from "../i18n";

export type ConnectionSettings = { team: number; manualIp: string; protocolKind: number };

export function SetupView({ settings, onApplied }: { settings: ConnectionSettings; onApplied: (next: ConnectionSettings) => void }) {
  const status = useCoreStatus();
  const [targetText, setTargetText] = useState(settings.team > 0 ? String(settings.team) : settings.manualIp);
  const [protocolKind, setProtocolKind] = useState(settings.protocolKind);
  const [radioIp, setRadioIp] = useState("");
  const [actionMessage, setActionMessage] = useState("");
  const [dirty, setDirty] = useState(false);
  const connected = status.commState === "connected";
  const locked = status.enabled || (connected && status.robot.enabled === true);

  const parsed = parseTarget(targetText);
  const validation = targetText.trim() !== "" && parsed === null ? t("队伍号须为非负整数，IP 须为 IPv4（如 10.12.34.2）。") : (radioIp.trim() !== "" && parseTarget(radioIp)?.kind !== "ip" ? t("Radio IP 须为 IPv4 地址。") : null);
  const hasChanges = dirty && validation === null && parsed !== null && (
    parsed.kind === "team" ? (parsed.team !== settings.team || settings.manualIp !== "") : parsed.ip !== settings.manualIp
  );

  const apply = async () => {
    if (!parsed) return;
    const team = parsed.kind === "team" ? parsed.team : 0;
    const manualIp = parsed.kind === "ip" ? parsed.ip : "";
    const rc = await core.configure(team, manualIp || null, protocolKind);
    if (rc !== 0) { setActionMessage(tf("应用失败（代码 %d）", rc)); return; }
    await core.start();
    onApplied({ team, manualIp, protocolKind });
    setDirty(false);
    setActionMessage(tf("已应用连接设置，正在寻找机器人。"));
  };

  const revert = () => {
    setTargetText(settings.team > 0 ? String(settings.team) : settings.manualIp);
    setProtocolKind(settings.protocolKind);
    setRadioIp("");
    setDirty(false);
  };

  return (
    <div className="page-inner">
      <DSPanel title={t("连接机器人")}>
        <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
          <span className={`ds-badge ${connected ? "" : ""}`} style={{ ["--tint" as string]: connected ? "var(--success)" : "var(--text-secondary)" }}>{connected ? t("已连接") : status.commState === "searching" ? t("正在寻找机器人") : t("尚未连接")}</span>
          {connected && <span style={{ fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace", fontSize: 12, color: "var(--text-secondary)" }}>{status.host}</span>}
          <span style={{ flex: 1 }} />
        </div>
        <label style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          <span style={{ fontSize: 13, fontWeight: 500 }}>{t("机器人类型")}</span>
          <DSSegmented title={t("机器人类型")} value={protocolKind} onChange={(value) => { setProtocolKind(value); setDirty(true); }}
            options={[{ value: 0, label: "roboRIO 1.0 / 2.0" }, { value: 1, label: "SystemCore · 实验性" }]} />
        </label>
        <label style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          <span style={{ fontSize: 13, fontWeight: 500 }}>{t("队伍号或 IP 地址")}</span>
          <input className="ds-input" style={{ width: "100%", fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace" }} placeholder={t("例如 1234 或 10.12.34.2")} value={targetText}
            onChange={(event) => { setTargetText(event.target.value); setDirty(true); }} aria-label={t("队伍号或 IP 地址")} />
        </label>
        <label style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          <span style={{ fontSize: 13, fontWeight: 500 }}>{t("Radio IP（可选）")}</span>
          <input className="ds-input" style={{ width: "100%", fontFamily: "ui-monospace, SFMono-Regular, Menlo, monospace" }} placeholder={t("留空自动：10.T.E.1")} value={radioIp}
            onChange={(event) => { setRadioIp(event.target.value); setDirty(true); }} aria-label={t("Radio IP（可选）")} />
          <span style={{ fontSize: 10, color: "var(--text-secondary)" }}>{t("Cudy TR1200 教程配置时留空 Radio IP：自动探测 10.T.E.1，roboRIO 由 IP/MAC binding 使用 10.T.E.2。")}</span>
        </label>
        {validation && <span style={{ fontSize: 13, color: "var(--warning)" }}>{validation}</span>}
        <div className="shell-divider" />
        <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
          {locked ? <span style={{ fontSize: 13, color: "var(--text-secondary)" }}>{t("先失能并结束练习，再更改连接目标。")}</span>
            : dirty ? <span style={{ fontSize: 13, color: "var(--text-secondary)" }}>{t("尚未应用；修改会保留到应用或还原")}</span> : null}
          <span style={{ flex: 1 }} />
          {dirty && <DSButton onClick={revert}>{t("还原")}</DSButton>}
          <DSButton color="accent" prominent disabled={!hasChanges || locked} onClick={apply}>{t("应用连接设置")}</DSButton>
        </div>
        {actionMessage && <span style={{ fontSize: 10, color: "var(--text-secondary)" }} aria-label={tf("操作结果：%@", actionMessage)}>{actionMessage}</span>}
      </DSPanel>
      <DSPanel title={t("内置 roboRIO 模拟器")}>
        <span className="pending-note">{t("模拟器启动按钮在随包分发模拟器后接入；可先手动运行模拟器并填 127.0.0.1 连接。")}</span>
      </DSPanel>
      <div style={{ fontSize: 10, color: "var(--text-secondary)", padding: "0 4px" }}>{t("仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。")}</div>
    </div>
  );
}

function parseTarget(text: string): { kind: "team"; team: number } | { kind: "ip"; ip: string } | null {
  const value = text.trim();
  if (value === "") return null;
  if (value.includes(".")) return /^\d{1,3}(\.\d{1,3}){3}$/.test(value) ? { kind: "ip", ip: value } : null;
  return /^\d+$/.test(value) ? { kind: "team", team: Number(value) } : null;
}
