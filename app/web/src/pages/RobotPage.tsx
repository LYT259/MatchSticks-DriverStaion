import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import type { PageProps } from "./types";
import "./Robot.css";

registerTranslations({
  "连接检查": "Connection Check", "机器人通信": "Robot Communication", "机器人无线电": "Robot Radio",
  "已响应": "Responding", "尚未检测到响应": "No response detected", "当前丢包率": "Packet Loss",
  "累计发送 %d · 接收 %d": "Sent %d · Received %d", "已配置 USB 直连地址": "USB direct address configured",
  "USB 直连地址未手动指定": "USB direct address not set manually", "FMS：不提供连接": "FMS: not provided",
  "机器人资源": "Robot Resources", "等待控制器回传资源数据": "Waiting for the controller to report resource data",
  "尚未连接机器人": "No robot connected", "空闲内存": "Free Memory", "可用磁盘": "Disk Free", "待复核": "Pending review",
  "CAN 总线": "CAN Bus", "总线利用率": "Bus Utilization", "总线离线次数": "Bus-off Count", "发送缓冲区已满": "TX Buffer Full",
  "接收错误": "RX Errors", "发送错误": "TX Errors", "电源与故障计数": "Power & Fault Counts", "电池电压": "Battery Voltage",
  "通信失能故障": "Comms Disable Faults", "12 V 失能故障": "12 V Disable Faults", "6 V 电源故障": "6 V Rail Faults",
  "5 V 电源故障": "5 V Rail Faults", "3.3 V 电源故障": "3.3 V Rail Faults", "设备版本": "Device Versions",
  "未连接；如有记录，显示上次收到的版本": "Not connected; shows the last received versions if any",
  "尚未收到版本信息。连接后由机器人程序提供。": "No version info yet. The robot program provides it once connected.",
  "%@ · 类型 %d": "%@ · type %d",
});

function ConnectionRow({ title, detail, symbol, active }: { title: string; detail: string; symbol: string; active: boolean }) {
  return (
    <div className="conn-row">
      <span className={`conn-symbol${active ? " on" : ""}`}><Symbol name={symbol} size={17} /></span>
      <span className="conn-text"><span className="callout w-medium">{title}</span><span className="caption secondary">{detail}</span></span>
    </div>
  );
}

function freeMemory(bytes: number): string {
  return bytes > 0 && bytes < 1_000_000 ? "<1 MB" : Math.round(bytes / 1_000_000) + " MB";
}

/** 0x0E 的总线利用率是 0–1 原始比例；与 0x05 CPU 的 0–100 刻度分开换算。 */
function formatCANUtilization(ratio: number | null | undefined): string {
  if (typeof ratio !== "number" || !Number.isFinite(ratio)) return "—";
  const scaled = Math.min(100, Math.max(0, ratio * 100));
  return (scaled === 0 ? 0 : scaled).toFixed(1) + "%";
}

function formatCANCount(count: number | null | undefined): string {
  return typeof count === "number" && Number.isFinite(count) ? String(count) : "—";
}

function ResourceRow({ label, value }: { label: string; value: string }) {
  return <div className="metric-row"><span className="secondary">{label}</span><span className="grow" /><span className="tabular">{value}</span></div>;
}

function RobotResources({ status }: Pick<PageProps, "status">) {
  const { cpuCores, ramFreeBytes, diskFreeBytes } = status;
  const connected = status.commState === "connected";
  if (!connected || (!cpuCores.length && ramFreeBytes == null && diskFreeBytes == null)) {
    return (
      <div className="empty-telemetry callout secondary with-symbol">
        <Symbol name="waveform.path" size={12} />{connected ? t("等待控制器回传资源数据") : t("尚未连接机器人")}
      </div>
    );
  }
  return <>
    {cpuCores.map((loads, index) => {
      // 0x05 的四档负载已经是百分数，逐核相加即可。
      const sum = loads.reduce((total, value) => total + value, 0);
      const percent = loads.length === 4 && Number.isFinite(sum) ? Math.min(100, Math.max(0, sum)) : null;
      const label = `CPU ${index}`;
      return (
        <div className="robot-core" key={index}>
          <ResourceRow label={label} value={percent == null ? "—" : Math.round(percent) + "%"} />
          {percent != null && (
            <div className="progress" role="progressbar" aria-label={label} aria-valuenow={percent} aria-valuemin={0} aria-valuemax={100}>
              <div className="progress-track">
                <div className={percent > 80 ? "progress-fill high" : "progress-fill"} style={{ width: percent + "%" }} />
              </div>
            </div>
          )}
        </div>
      );
    })}
    {cpuCores.length > 0 && <div className="panel-divider" />}
    <ResourceRow label={t("空闲内存")} value={ramFreeBytes == null ? "—" : freeMemory(ramFreeBytes)} />
    <ResourceRow label={t("可用磁盘")} value={diskFreeBytes == null ? t("待复核") : (diskFreeBytes / 1e9).toFixed(1) + " GB"} />
  </>;
}

/** Robot page — port of RobotView. Fault counters, CAN error counts and device versions are not reported
 *  by the core FFI yet; those cells show "—" instead of inventing numbers. */
export function RobotPage({ status }: PageProps) {
  const connected = status.commState === "connected";
  const unreported = "—";
  return (
    <div className="scroll-page robot">
      <Panel title={t("连接检查")}>
        <div className="conn-columns">
          <div className="conn-col">
            <ConnectionRow title={t("机器人通信")} detail={connected ? (status.host ?? "") : t("尚未连接")} symbol="antenna.radiowaves.left.and.right" active={connected} />
            <ConnectionRow title={t("机器人无线电")} detail={t("尚未检测到响应")} symbol="wifi" active={false} />
          </div>
          <div className="vdivider" />
          <div className="conn-col">
            <div className="metric">
              <span className="fs12 secondary with-symbol"><Symbol name="waveform.path" size={12} />{t("当前丢包率")}</span>
              <span className="metric-value fs22 w-semibold tabular">{connected && status.lossPercent !== null ? `${status.lossPercent.toFixed(1)}%` : "—"}</span>
            </div>
            <span className="caption secondary tabular">{t("累计发送 %d · 接收 %d").replace("%d", String(status.txCount ?? 0)).replace("%d", String(status.rxCount ?? 0))}</span>
          </div>
        </div>
        <div className="panel-divider" />
        <div className="conn-footer caption secondary">
          <span className="with-symbol"><Symbol name="cable.connector" size={10} />{t("USB 直连地址未手动指定")}</span>
          <span className="grow" />
          <span>{t("FMS：不提供连接")}</span>
        </div>
      </Panel>
      <div className="robot-grid">
        <Panel title={t("机器人资源")}>
          <RobotResources status={status} />
        </Panel>
        <Panel title={t("CAN 总线")}>
          <div className="metric-row"><span className="secondary">{t("总线利用率")}</span><span className="grow" /><span className="tabular">{connected ? formatCANUtilization(status.canUtilizationPercent) : "—"}</span></div>
          <div className="panel-divider" />
          <div className="metric-row"><span className="secondary">{t("总线离线次数")}</span><span className="grow" /><span className="tabular">{connected ? formatCANCount(status.canBusOffCount) : "—"}</span></div>
          <div className="metric-row"><span className="secondary">{t("发送缓冲区已满")}</span><span className="grow" /><span className="tabular">{connected ? formatCANCount(status.canTxFullCount) : "—"}</span></div>
          <div className="metric-row"><span className="secondary">{t("接收错误")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
          <div className="metric-row"><span className="secondary">{t("发送错误")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
        </Panel>
        <Panel title={t("电源与故障计数")}>
          <div className="metric-row"><span className="secondary">{t("电池电压")}</span><span className="grow" /><span className="tabular">{connected && status.batteryVoltage !== null ? `${status.batteryVoltage.toFixed(2)} V` : "—"}</span></div>
          <div className="metric-row"><span className="secondary">{t("通信失能故障")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
          <div className="metric-row"><span className="secondary">{t("12 V 失能故障")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
          <div className="panel-divider" />
          <div className="metric-row"><span className="secondary">{t("6 V 电源故障")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
          <div className="metric-row"><span className="secondary">{t("5 V 电源故障")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
          <div className="metric-row"><span className="secondary">{t("3.3 V 电源故障")}</span><span className="grow" /><span className="tabular">{unreported}</span></div>
        </Panel>
      </div>
      <Panel title={t("设备版本")} subtitle={connected ? undefined : t("未连接；如有记录，显示上次收到的版本")}>
        <span className="callout secondary">{t("尚未收到版本信息。连接后由机器人程序提供。")}</span>
      </Panel>
    </div>
  );
}
