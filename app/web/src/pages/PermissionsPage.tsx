import { useState } from "react";
import { t, registerTranslations } from "../i18n";
import { core, type GlobalStopState, type LifecycleMonitorState } from "../core";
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
  "键盘快捷键": "Keyboard Shortcuts",
  "全局急停监听已就绪": "Global E-Stop ready",
  "需要输入监控权限": "Input Monitoring required",
  "安全输入已开启": "Secure Input active",
  "全局停机监听未运行": "Global stop listener unavailable",
  "当前桌面环境不支持": "Not supported in this desktop session",
  "正在等待监听状态": "Waiting for listener status",
  "机器人使能或练习运行时，在其他应用中也可按空格急停、按主键盘或小键盘回车失能。":
    "While enabled or running Practice, press Space to E-Stop or Return or keypad Enter to disable from any app.",
  "缺少「输入监控」权限，全局停机监听未就绪，无法使能机器人。请先点击下方「请求输入监控权限」，或在系统设置中开启。":
    "Input Monitoring permission is missing. Global stop monitoring is unavailable and robot enable is blocked. Click Request Input Monitoring below or enable it in System Settings.",
  "全局停机键监听器未启动或已停止，无法使能机器人。请先重新检测，必要时退出并重新打开应用。":
    "The global stop key listener is not running. Robot enable is blocked. Check again, then quit and reopen the app if needed.",
  "当前桌面环境不支持只读全局停机键监听（例如 Linux Wayland 会话），无法使能真实机器人。如需使用，请在登录时切换到 X11 会话。":
    "This desktop session does not support read-only global stop key monitoring (such as Linux Wayland); enabling a real robot is blocked. Switch to an X11 session at login if needed.",
  "尚未收到系统全局停机监听状态，在就绪前无法使能机器人。":
    "Global stop listener status has not been reported yet; robot enable is blocked until it is ready.",
  "在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。安装新的未公证版本后，可能需要重新勾选。若已勾选仍未就绪，请退出并重新打开应用。":
    "In System Settings → Privacy & Security → Input Monitoring, turn on MatchSticks Driver Station. You may need to toggle it again after installing an updated ad-hoc build. If it is on but the listener is still unavailable, quit and reopen the app.",
  "Linux Wayland 会话不提供只读全局按键事件，为遵守安全门禁，后端不会误报就绪。":
    "Linux Wayland sessions do not provide read-only global key events; to uphold the safety gate, the backend will not falsely report ready.",
  "请求输入监控权限": "Request Input Monitoring",
  "输入监控权限已授予。": "Input Monitoring permission is granted.",
  "已请求「输入监控」权限；如系统已弹出提示，请按指引授权并重启应用。":
    "Requested Input Monitoring permission; if a system prompt appeared, grant access and reopen the app if needed.",
  "当前平台不支持此授权请求，或请求未成功。": "This platform does not support the permission request, or the request did not succeed.",
  "当前状态不需要请求「输入监控」权限。": "Input Monitoring permission is not requested in the current state.",
  "回环探针会话豁免中：仅针对本机回环模拟器放行使能，全局停机监听本身仍未就绪。":
    "Loopback probe exemption active: enabling is allowed only for a local loopback simulator while global stop monitoring remains unready.",
  "监听状态：": "Listener state: ",
  "系统睡眠与锁屏保护": "Sleep & Lock Protection",
  "系统生命周期监视已启用": "Lifecycle monitor active",
  "应用退出、主窗口关闭、系统睡眠、锁屏或切换用户时，会自动失能机器人并中止练习赛。":
    "When the app quits, the main window closes, or the system sleeps, locks, or switches users, the robot is automatically disabled and Practice is stopped.",
  "睡眠 / 锁屏不会自动失能": "Sleep / lock screen will not auto-disable",
  "系统电源或锁屏监视器不可用，系统睡眠 / 锁屏不会自动失能机器人；请在离开电脑前手动失能。":
    "System power or lock-screen monitoring is unavailable. Sleep / lock screen will not auto-disable the robot; disable manually before leaving the computer.",
  "正在等待生命周期监视状态": "Waiting for lifecycle monitor status",
  "尚未收到系统生命周期监视状态；在确认启用前，请勿依赖睡眠或锁屏自动失能。":
    "System lifecycle monitor status has not been reported yet; do not rely on automatic disable on sleep or screen lock until confirmed.",
  "监视状态：": "Monitor state: ",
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
  "已重新触发连接与状态检测。": "Recheck triggered for connection and listener status.",
  "已刷新状态；请按上方指引核对本机防火墙入站规则。": "Status refreshed; check your system firewall inbound rules using the guidance above.",
  "确认本机与机器人位于同一网络，并允许系统防火墙放行 UDP 1110/1150 与 TCP 1740。":
    "Make sure this computer and the robot share a network and your firewall allows UDP 1110/1150 and TCP 1740.",
  "在系统防火墙设置中检查 MatchSticks Driver Station 是否允许接收局域网传入连接。":
    "In your system firewall settings, verify that MatchSticks Driver Station is allowed to receive incoming LAN connections.",
});

type Tone = "success" | "warning" | "neutral" | "danger";

interface EvidencePresentation {
  badge: string;
  tone: Tone;
  symbol: string;
  explanation: string;
  footnote?: string;
}

/** LocalNetworkEvidence, derived from the connection state (the SwiftUI app's `init(commState:)`). */
function networkEvidence(status: PageProps["status"]): EvidencePresentation {
  const loopback = status.host === "localhost" || status.host === "::1" || /^127\./.test(status.host ?? "");
  if (status.commState === "connected") {
    return loopback
      ? { badge: t("已连接本机模拟器"), tone: "warning", symbol: "info.circle", explanation: t("本机连接正常，但它不能验证真实机器人所需的本地网络权限。") }
      : { badge: t("机器人通信正常"), tone: "success", symbol: "checkmark.circle.fill", explanation: t("已与 %@ 建立通信，当前连接可用。").replace("%@", status.host ?? "") };
  }
  return { badge: t("尚未通过连接验证"), tone: "warning", symbol: "info.circle", explanation: t("目前没有机器人连接记录可用于确认网络访问。连接失败时，可先检查本地网络权限。") };
}

function globalStopPresentation(state: GlobalStopState): EvidencePresentation {
  switch (state) {
    case "ready":
      return {
        badge: t("全局急停监听已就绪"),
        tone: "success",
        symbol: "checkmark.circle.fill",
        explanation: t("机器人使能或练习运行时，在其他应用中也可按空格急停、按主键盘或小键盘回车失能。"),
        footnote: t("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。安装新的未公证版本后，可能需要重新勾选。若已勾选仍未就绪，请退出并重新打开应用。"),
      };
    case "permissionRequired":
      return {
        badge: t("需要输入监控权限"),
        tone: "warning",
        symbol: "exclamationmark.triangle.fill",
        explanation: t("缺少「输入监控」权限，全局停机监听未就绪，无法使能机器人。请先点击下方「请求输入监控权限」，或在系统设置中开启。"),
        footnote: t("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。安装新的未公证版本后，可能需要重新勾选。若已勾选仍未就绪，请退出并重新打开应用。"),
      };
    case "secureInput":
      return {
        badge: t("安全输入已开启"),
        tone: "warning",
        symbol: "exclamationmark.triangle.fill",
        explanation: t("macOS 安全输入正在阻止全局停机键。请退出密码输入或关闭终端的安全键盘输入，然后重新检测。"),
        footnote: t("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。安装新的未公证版本后，可能需要重新勾选。若已勾选仍未就绪，请退出并重新打开应用。"),
      };
    case "listenerUnavailable":
      return {
        badge: t("全局停机监听未运行"),
        tone: "danger",
        symbol: "exclamationmark.triangle.fill",
        explanation: t("全局停机键监听器未启动或已停止，无法使能机器人。请先重新检测，必要时退出并重新打开应用。"),
        footnote: t("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。安装新的未公证版本后，可能需要重新勾选。若已勾选仍未就绪，请退出并重新打开应用。"),
      };
    case "notSupported":
      return {
        badge: t("当前桌面环境不支持"),
        tone: "danger",
        symbol: "exclamationmark.triangle.fill",
        explanation: t("当前桌面环境不支持只读全局停机键监听（例如 Linux Wayland 会话），无法使能真实机器人。如需使用，请在登录时切换到 X11 会话。"),
        footnote: t("Linux Wayland 会话不提供只读全局按键事件，为遵守安全门禁，后端不会误报就绪。"),
      };
    default:
      return {
        badge: t("正在等待监听状态"),
        tone: "warning",
        symbol: "info.circle",
        explanation: t("尚未收到系统全局停机监听状态，在就绪前无法使能机器人。"),
      };
  }
}

function lifecyclePresentation(state: LifecycleMonitorState): EvidencePresentation {
  switch (state) {
    case "active":
      return {
        badge: t("系统生命周期监视已启用"),
        tone: "success",
        symbol: "checkmark.circle.fill",
        explanation: t("应用退出、主窗口关闭、系统睡眠、锁屏或切换用户时，会自动失能机器人并中止练习赛。"),
      };
    case "unavailable":
      return {
        badge: t("睡眠 / 锁屏不会自动失能"),
        tone: "warning",
        symbol: "exclamationmark.triangle.fill",
        explanation: t("系统电源或锁屏监视器不可用，系统睡眠 / 锁屏不会自动失能机器人；请在离开电脑前手动失能。"),
      };
    default:
      return {
        badge: t("正在等待生命周期监视状态"),
        tone: "neutral",
        symbol: "info.circle",
        explanation: t("尚未收到系统生命周期监视状态；在确认启用前，请勿依赖睡眠或锁屏自动失能。"),
      };
  }
}

const CHECKING = (): EvidencePresentation => ({
  badge: t("正在检测本地网络"), tone: "warning", symbol: "info.circle",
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

function PermIcon({ name, size = 25 }: { name: string; size?: number }) {
  return <span className="perm-icon"><Symbol name={name} size={size} weight="light" /></span>;
}

function isMacPlatform(): boolean {
  if (isReferenceMode()) return true;
  if (typeof navigator === "undefined") return true;
  return /Mac|Darwin/i.test(navigator.platform || navigator.userAgent || "");
}

/** Permissions & help page — port of PermissionsView with ADR-0021 global stop & lifecycle status. */
export function PermissionsPage({ status }: PageProps) {
  const macOS = isMacPlatform();
  const network = isReferenceMode() ? CHECKING() : networkEvidence(status);
  const stopInfo = globalStopPresentation(status.globalStopState);
  const lifecycleInfo = lifecyclePresentation(status.lifecycleMonitor);
  const [settingsMessage, setSettingsMessage] = useState("");
  const openSettings = () => setSettingsMessage(t("无法直接打开对应页面，请从「系统设置」按上方路径进入。"));
  const recheckLocalNetwork = () => {
    core.refresh().catch(() => undefined);
    setSettingsMessage(t("已重新触发连接与状态检测。"));
  };
  const recheckFirewall = () => {
    core.refresh().catch(() => undefined);
    setSettingsMessage(t("已刷新状态；请按上方指引核对本机防火墙入站规则。"));
  };
  const requestDisabled = status.globalStopState !== "permissionRequired";
  const requestListenAccess = async () => {
    if (status.globalStopState !== "permissionRequired") {
      setSettingsMessage(t("当前状态不需要请求「输入监控」权限。"));
      return;
    }
    try {
      const granted = await core.requestListenAccess();
      setSettingsMessage(granted > 0
        ? t("输入监控权限已授予。")
        : t("已请求「输入监控」权限；如系统已弹出提示，请按指引授权并重启应用。"));
    } catch {
      setSettingsMessage(t("当前平台不支持此授权请求，或请求未成功。"));
    }
  };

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
        {macOS ? (
          <div className="perm-steps">
            <Step number={1}>{t("打开「系统设置」，进入「隐私与安全性 → 本地网络」。")}</Step>
            <Step number={2}>{t("找到 MatchSticks Driver Station 并开启访问权限。")}</Step>
            <Step number={3}>{t("回到应用，确认 Mac 与机器人位于同一网络，并核对连接设置。")}</Step>
          </div>
        ) : (
          <span className="callout">{t("确认本机与机器人位于同一网络，并允许系统防火墙放行 UDP 1110/1150 与 TCP 1740。")}</span>
        )}
        <div className="perm-footer">
          {macOS ? <span className="caption secondary">{t("macOS 15 及更新系统提供本地网络权限设置。")}</span> : null}
          <span className="grow" />
          <button type="button" className="btn" data-testid="recheck-local-network" onClick={recheckLocalNetwork}>{t("重新检测")}</button>
          {macOS ? <button type="button" className="btn" onClick={openSettings}>{t("打开隐私与安全性")}</button> : null}
        </div>
      </Panel>
      <div data-testid="global-stop-panel">
        <Panel title={t("键盘快捷键")}>
          <div className="perm-row">
            <PermIcon name="keyboard" />
            <div className="perm-text">
              <div className="perm-badges">
                <Badge tone={stopInfo.tone} symbol={stopInfo.symbol}>{stopInfo.badge}</Badge>
                {status.stopGateExempt ? (
                  <span data-testid="perm-stop-gate-exempt">
                    <Badge tone="warning" symbol="info.circle">{t("回环探针豁免中")}</Badge>
                  </span>
                ) : null}
              </div>
              <span className="callout">{stopInfo.explanation}</span>
              {status.stopGateExempt ? (
                <span className="callout warning-text">
                  {t("回环探针会话豁免中：仅针对本机回环模拟器放行使能，全局停机监听本身仍未就绪。")}
                </span>
              ) : null}
              {stopInfo.footnote ? <span className="caption secondary">{stopInfo.footnote}</span> : null}
            </div>
          </div>
          <div className="perm-footer">
            <span className="caption secondary">{t("监听状态：")}<span className="mono">{status.globalStopState}</span></span>
            <span className="grow" />
            <button type="button" className="btn" data-testid="request-listen-access" disabled={requestDisabled} onClick={requestListenAccess}>
              {t("请求输入监控权限")}
            </button>
            <button type="button" className="btn" onClick={openSettings}>{t("打开隐私与安全性")}</button>
            <button type="button" className="btn" onClick={() => { core.refresh().catch(() => undefined); setSettingsMessage(""); }}>
              {t("重新检测")}
            </button>
          </div>
        </Panel>
      </div>
      <div data-testid="lifecycle-panel">
        <Panel title={t("系统睡眠与锁屏保护")}>
          <div className="perm-row">
            <PermIcon name="desktopcomputer" size={26} />
            <div className="perm-text">
              <Badge tone={lifecycleInfo.tone} symbol={lifecycleInfo.symbol}>{lifecycleInfo.badge}</Badge>
              <span className="callout">{lifecycleInfo.explanation}</span>
            </div>
          </div>
          <div className="perm-footer">
            <span className="caption secondary">{t("监视状态：")}<span className="mono">{status.lifecycleMonitor}</span></span>
            <span className="grow" />
          </div>
        </Panel>
      </div>
      <Panel title={t("防火墙")}>
        <div className="perm-row">
          <PermIcon name="shield" />
          <div className="perm-text">
            <Badge tone="warning" symbol="info.circle">{t("尚未启动入站验证")}</Badge>
            <span className="callout">{t("应用启动后会自动检查入站连接。")}</span>
          </div>
        </div>
        <div className="panel-divider" />
        <span className="callout">
          {macOS
            ? t("在「系统设置 → 网络 → 防火墙 → 选项」中，检查 MatchSticks Driver Station 是否允许接收传入连接。保留其他应用的防火墙设置即可。")
            : t("在系统防火墙设置中检查 MatchSticks Driver Station 是否允许接收局域网传入连接。")}
        </span>
        <div className="perm-footer">
          <span className="caption secondary">{t("只验证当前地址和端口的 TCP 入站路径。")}</span>
          <span className="grow" />
          <button type="button" className="btn" data-testid="recheck-firewall" onClick={recheckFirewall}>{t("重新检测")}</button>
          <button type="button" className="btn" onClick={openSettings}>{t("打开防火墙设置")}</button>
        </div>
      </Panel>
      {settingsMessage ? <div className="callout secondary with-symbol"><Symbol name="info.circle" size={12} />{settingsMessage}</div> : null}
    </div>
  );
}
