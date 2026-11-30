import { useState } from "react";
import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { isReferenceMode } from "../reference";
import type { PageProps } from "./types";
import "./Permissions.css";

registerTranslations({
  "本地网络": "Local Network", "正在检测本地网络": "Checking Local Network", "本地网络检测已跳过": "Local network check skipped",
  "机器人通信正常": "Robot communication OK", "非回环 NI 服务发现已验证": "Non-loopback NI discovery verified",
  "已连接本机模拟器": "Connected to the local simulator", "本地网络访问被拒绝": "Local network access denied",
  "尚未通过连接验证": "Not verified by a connection yet",
  "正在等待真实非回环机器人连接或本地服务发现证据。": "Waiting for a real non-loopback robot connection or local service discovery evidence.",
  "AUTO_SIM 已跳过本地网络发现；本会话没有可验证的真实网络证据。": "AUTO_SIM skipped local network discovery; this session has no verifiable real-network evidence.",
  "已与 %@ 建立通信，当前连接可用。": "Communication with %@ established; the connection is usable.",
  "已观察到非回环接口上的 NI 服务发现；这只证明当前发现路径可用，不代表机器人已可达。": "NI service discovery was seen on a non-loopback interface; this only proves discovery works, not that the robot is reachable.",
  "本机连接正常，但它不能验证真实机器人所需的本地网络权限。": "The local connection works, but it cannot verify the local network permission a real robot needs.",
  "系统明确拒绝了本地网络访问。请在「隐私与安全性 → 本地网络」允许后重新检测。": "The system denied local network access. Allow it under Privacy & Security → Local Network, then check again.",
  "目前没有机器人连接记录可用于确认网络访问。连接失败时，可先检查本地网络权限。": "No robot connection on record to confirm network access. If connecting fails, check the local network permission first.",
  "应用无法直接读取本地网络授权状态；未连接也可能由网络、地址或机器人状态引起。": "The app cannot read the local network permission directly; a failed connection can also come from the network, the address or the robot.",
  "打开「系统设置」，进入「隐私与安全性 → 本地网络」。": "Open System Settings and go to Privacy & Security → Local Network.",
  "找到 MatchSticks Driver Station 并开启访问权限。": "Find MatchSticks Driver Station and turn on access.",
  "回到应用，确认 Mac 与机器人位于同一网络，并核对连接设置。": "Back in the app, make sure the Mac and the robot are on the same network and check the connection settings.",
  "macOS 15 及更新系统提供本地网络权限设置。": "macOS 15 and later provide the local network permission setting.",
  "重新检测": "Check Again", "打开隐私与安全性": "Open Privacy & Security",
  "键盘快捷键": "Keyboard Shortcuts", "无需额外授权": "No extra permission needed",
  "当前尚未提供后台全局快捷键。切换到其他应用后，请勿依赖键盘快捷键操作机器人。": "There are no global background shortcuts yet. After switching to another app, do not rely on keyboard shortcuts to drive the robot.",
  "系统的「输入监控」已授权，当前版本暂不使用此权限。": "Input Monitoring is granted; this version does not use it yet.",
  "「输入监控」未授权不影响当前功能，无需为此开启权限。": "Input Monitoring is not granted; current features do not need it, so no need to enable it.",
  "输入监控仅用于将来的后台按键功能。": "Input Monitoring is only for future background key handling.",
  "防火墙": "Firewall", "尚未启动入站验证": "Inbound check not started", "入站验证已跳过": "Inbound check skipped",
  "正在启动入站验证": "Starting inbound check", "正在等待入站验证": "Waiting for inbound check", "入站 TCP 验证通过": "Inbound TCP check passed",
  "未获得可用局域网地址": "No usable LAN address", "入站验证未完成": "Inbound check did not complete", "尚未验证入站连接": "Inbound connection not verified yet",
  "应用启动后会自动检查入站连接。": "After launch the app checks inbound connections automatically.",
  "AUTO_SIM 已跳过局域网入站验证；本会话不监听临时验证端口。": "AUTO_SIM skipped the LAN inbound check; this session does not listen on a temporary verification port.",
  "正在准备临时入站验证端口。": "Preparing a temporary inbound verification port.",
  "让同一网络的另一台设备访问验证地址；收到有效非回环请求后才算成功。": "Have another device on the same network open the verification address; it only counts once a valid non-loopback request arrives.",
  "本次启动已收到有效非回环入站请求；这不等于读取了防火墙规则，也不代表所有端口或协议都可用。": "A valid non-loopback inbound request arrived this launch; this is not a readout of firewall rules and does not mean every port or protocol works.",
  "请连接 Wi-Fi 或有线网络后重新检测；这不表示防火墙拒绝。": "Connect to Wi-Fi or Ethernet and check again; this does not mean the firewall refused.",
  "验证服务未能完成，请重新检测；这不表示防火墙拒绝。": "The verification service did not finish; check again. This does not mean the firewall refused.",
  "超时前没有收到有效非回环请求；这不表示防火墙拒绝。": "No valid non-loopback request arrived before the timeout; this does not mean the firewall refused.",
  "在同一网络的另一台设备打开：": "On another device on the same network, open:",
  "验证成功后监听会自动关闭；重新启动应用会重新检测。": "The listener closes automatically after a successful check; relaunching the app checks again.",
  "可点击重新检测再试。": "You can press Check Again to retry.",
  "在「系统设置 → 网络 → 防火墙 → 选项」中，检查 MatchSticks Driver Station 是否允许接收传入连接。保留其他应用的防火墙设置即可。": "Under System Settings → Network → Firewall → Options, check that MatchSticks Driver Station may accept incoming connections. Leave other apps' firewall settings as they are.",
  "只验证当前地址和端口的 TCP 入站路径。": "Only the TCP inbound path of the current address and port is verified.",
  "打开防火墙设置": "Open Firewall Settings",
  "无法直接打开对应页面，请从「系统设置」按上方路径进入。": "That page cannot be opened directly; go there from System Settings using the path above.",
  "已请求打开系统设置；若未跳转到对应页面，请按上方路径进入。": "System Settings was asked to open; if it did not land on the page, follow the path above.",
});

type Tone = "success" | "warning" | "neutral" | "danger";

/** LocalNetworkEvidence, derived from the connection state (the SwiftUI app's `init(commState:)`). */
function networkEvidence(status: PageProps["status"]): { badge: string; tone: Tone; symbol: string; explanation: string } {
  const loopback = status.host === "localhost" || status.host === "::1" || /^127\./.test(status.host ?? "");
  if (status.commState === "connected") {
    return loopback
      ? { badge: t("已连接本机模拟器"), tone: "warning", symbol: "info.circle", explanation: t("本机连接正常，但它不能验证真实机器人所需的本地网络权限。") }
      : { badge: t("机器人通信正常"), tone: "success", symbol: "checkmark.circle.fill", explanation: t("已与 %@ 建立通信，当前连接可用。").replace("%@", status.host ?? "") };
  }
  return { badge: t("尚未通过连接验证"), tone: "warning", symbol: "info.circle", explanation: t("目前没有机器人连接记录可用于确认网络访问。连接失败时，可先检查本地网络权限。") };
}

const CHECKING = () => ({
  badge: t("正在检测本地网络"), tone: "warning" as Tone, symbol: "info.circle",
  explanation: t("正在等待真实非回环机器人连接或本地服务发现证据。"),
});

function Badge({ tone, symbol, children }: { tone: Tone; symbol: string; children: string }) {
  return (
    <span className={`badge tone-${tone}`}>
      <Symbol name={symbol} size={11} weight="medium" />
      {children}
    </span>
  );
}

function Step({ number, children }: { number: number; children: string }) {
  return (
    <div className="perm-step">
      <span className="step-number caption w-semibold">{number}</span>
      <span className="callout">{children}</span>
    </div>
  );
}

function PermIcon({ name }: { name: string }) {
  return <span className="perm-icon"><Symbol name={name} size={25} weight="light" /></span>;
}

/** Permissions & help page — port of PermissionsView. */
export function PermissionsPage({ status }: PageProps) {
  // The SwiftUI reference fixture renders with its permission monitor still in `.checking` (it never
  // ran offscreen); keep that state in reference mode. Live, the Tauri shell has no monitor yet, so
  // the evidence comes from the connection state and the firewall check reads "not started".
  const network = isReferenceMode() ? CHECKING() : networkEvidence(status);
  const [inputMonitoringOK] = useState(false);
  const [settingsMessage, setSettingsMessage] = useState("");
  const openSettings = () => setSettingsMessage(t("无法直接打开对应页面，请从「系统设置」按上方路径进入。"));

  return (
    <div className="scroll-page permissions">
      <Panel title={t("本地网络")}>
        <div className="perm-row">
          <PermIcon name="network" />
          <div className="perm-text">
            <Badge tone={network.tone} symbol={network.symbol}>{network.badge}</Badge>
            <span className="callout">{network.explanation}</span>
            <span className="caption secondary">{t("应用无法直接读取本地网络授权状态；未连接也可能由网络、地址或机器人状态引起。")}</span>
          </div>
        </div>
        <div className="panel-divider" />
        <div className="perm-steps">
          <Step number={1}>{t("打开「系统设置」，进入「隐私与安全性 → 本地网络」。")}</Step>
          <Step number={2}>{t("找到 MatchSticks Driver Station 并开启访问权限。")}</Step>
          <Step number={3}>{t("回到应用，确认 Mac 与机器人位于同一网络，并核对连接设置。")}</Step>
        </div>
        <div className="perm-footer">
          <span className="caption secondary">{t("macOS 15 及更新系统提供本地网络权限设置。")}</span>
          <span className="grow" />
          <button type="button" className="btn" onClick={() => setSettingsMessage("")}>{t("重新检测")}</button>
          <button type="button" className="btn" onClick={openSettings}>{t("打开隐私与安全性")}</button>
        </div>
      </Panel>
      <Panel title={t("键盘快捷键")}>
        <div className="perm-row">
          <PermIcon name="keyboard" />
          <div className="perm-text">
            <Badge tone="success" symbol="checkmark.circle">{t("无需额外授权")}</Badge>
            <span className="callout">{t("当前尚未提供后台全局快捷键。切换到其他应用后，请勿依赖键盘快捷键操作机器人。")}</span>
            <span className="caption secondary">{inputMonitoringOK
              ? t("系统的「输入监控」已授权，当前版本暂不使用此权限。")
              : t("「输入监控」未授权不影响当前功能，无需为此开启权限。")}</span>
          </div>
        </div>
        <div className="perm-footer">
          <span className="caption secondary">{t("输入监控仅用于将来的后台按键功能。")}</span>
          <span className="grow" />
          <button type="button" className="btn">{t("重新检测")}</button>
        </div>
      </Panel>
      <Panel title={t("防火墙")}>
        <div className="perm-row">
          <PermIcon name="shield" />
          <div className="perm-text">
            <Badge tone="warning" symbol="info.circle">{t("尚未启动入站验证")}</Badge>
            <span className="callout">{t("应用启动后会自动检查入站连接。")}</span>
          </div>
        </div>
        <div className="panel-divider" />
        <span className="callout">{t("在「系统设置 → 网络 → 防火墙 → 选项」中，检查 MatchSticks Driver Station 是否允许接收传入连接。保留其他应用的防火墙设置即可。")}</span>
        <div className="perm-footer">
          <span className="caption secondary">{t("只验证当前地址和端口的 TCP 入站路径。")}</span>
          <span className="grow" />
          <button type="button" className="btn">{t("重新检测")}</button>
          <button type="button" className="btn" onClick={openSettings}>{t("打开防火墙设置")}</button>
        </div>
      </Panel>
      {settingsMessage ? <div className="callout secondary with-symbol"><Symbol name="info.circle" size={12} />{settingsMessage}</div> : null}
    </div>
  );
}
