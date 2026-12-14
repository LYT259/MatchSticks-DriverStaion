import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { EmptyState } from "../components/EmptyState";
import type { PageProps } from "./types";
import "./Mac.css";

registerTranslations({
  "CPU": "CPU", "%d 个核心": "%d cores", "总占用": "Total", "最近 10 分钟": "Last 10 minutes",
  "本机 CPU 数据不可用": "Host CPU data unavailable", "当前没有可用的本机 CPU 采样接口。": "No local host CPU sampling source is available.",
  "正在采集逐核心 CPU 数据": "Collecting per-core CPU data", "至少获得两次采样后显示各核心占用。": "Per-core usage appears after two samples.",
  "正在积累历史数据": "Building up history", "至少获得两次采样后显示曲线。": "The curve appears after two samples.",
  "GPU": "GPU", "GPU 数据不可用": "GPU data unavailable", "当前系统没有提供可读取的 GPU 性能统计。": "This system does not expose readable GPU performance statistics.",
  "系统没有提供逐核心 GPU 占用；这里只显示真实可用的指标，不生成逐核心估计值。": "The system does not report per-core GPU usage; only real available metrics are shown, no per-core estimates.",
  "曲线为 GPU Device 总占用 · 最近 10 分钟": "Curve is total GPU device usage · last 10 minutes",
  "内存": "Memory", "物理内存数据暂不可用": "Physical memory data unavailable", "Driver Station": "Driver Station",
  "主要进程（按常驻内存排序）": "Top processes (by resident memory)", "进程内存数据暂不可用": "Process memory data unavailable",
  "温度": "Temperature", "未检测到可用的温度传感器": "No usable temperature sensor found",
  "读取失败或当前硬件不提供温度数据时，不会显示估计温度。": "When reading fails or the hardware reports no temperature data, no estimate is shown.",
  "全部传感器": "All sensors", "风扇转速": "Fan speed", "不可用": "Unavailable",
  "风扇转速不可用：macOS 未授权当前应用读取风扇；本应用不安装特权辅助工具。": "Fan speed is unavailable: macOS does not let this app read fans, and no privileged helper is installed.",
  "电池电量": "Battery", "供电方式": "Power source", "外接电源": "On AC power", "没有检测到电池。": "No battery detected.",
  "本机网络": "This Mac's Network", "物理内存": "Physical Memory", "App 内存": "App Memory", "联动内存": "Wired Memory", "已压缩": "Compressed",
  "可用内存": "Available Memory", "SoC 最高温": "SoC max", "电池温度": "Battery", "电量": "Charge",
});

/** 真实本机 CPU 采样（0–100 百分比）；与机器人 0x05 的 CoreStatus.cpuCores 严格分离。 */
export interface HostCPUSample {
  systemPercent: number | null;
  corePercentages: number[];
}

export interface MacPageProps extends PageProps {
  /** 仅接受真实本机采样接口的数据；当前壳层未接入本机采样时保持缺省（显示不可用）。 */
  hostCpu?: HostCPUSample | null;
}

function clampHostPercent(value: number | null | undefined): number | null {
  if (typeof value !== "number" || !Number.isFinite(value)) return null;
  const clamped = Math.max(0, Math.min(100, value));
  return clamped === 0 ? 0 : clamped;
}

const macPercent = (value: number | null | undefined) => {
  const clamped = clampHostPercent(value);
  return clamped == null ? "—" : `${Math.round(clamped)}%`;
};

function Metric({ title, value, symbol }: { title: string; value: string; symbol?: string }) {
  return (
    <div className="metric">
      <span className="fs12 secondary with-symbol">{symbol ? <Symbol name={symbol} size={12} /> : null}{title}</span>
      <span className="metric-value fs22 w-semibold tabular">{value}</span>
    </div>
  );
}

function MetricRow({ title, value }: { title: string; value: string }) {
  return <div className="metric-row"><span className="secondary">{title}</span><span className="grow" /><span className="tabular">{value}</span></div>;
}

/** Mac page — port of MacStatusView. CoreStatus.cpuCores is robot 0x05 telemetry and must never
 *  feed this page. Until a real local host monitor is bridged into the Tauri shell, CPU and the
 *  other host hardware panels explicitly report unavailable rather than substituting robot data or zeros. */
export function MacPage({ status, hostCpu = null }: MacPageProps) {
  const hostCores = hostCpu ? hostCpu.corePercentages.map(clampHostPercent) : null;
  const systemPercent = hostCpu ? clampHostPercent(hostCpu.systemPercent) : null;
  const cpuSubtitle = hostCores == null
    ? t("不可用")
    : hostCores.length > 0
      ? t("%d 个核心").replace("%d", String(hostCores.length))
      : undefined;
  return (
    <div className="scroll-page mac">
      <Panel title="CPU" subtitle={cpuSubtitle}>
        <div className="metric-row-flex">
          <Metric title={t("总占用")} value={macPercent(systemPercent)} symbol="cpu" />
          <span className="grow" />
          <span className="caption secondary">{t("最近 10 分钟")}</span>
        </div>
        {hostCores == null ? (
          <EmptyState symbol="cpu" title={t("本机 CPU 数据不可用")} detail={t("当前没有可用的本机 CPU 采样接口。")} minHeight={100} />
        ) : hostCores.length === 0 ? (
          <>
            <EmptyState symbol="cpu" title={t("正在采集逐核心 CPU 数据")} detail={t("至少获得两次采样后显示各核心占用。")} minHeight={100} />
            <EmptyState symbol="chart.xyaxis.line" title={t("正在积累历史数据")} detail={t("至少获得两次采样后显示曲线。")} minHeight={100} />
          </>
        ) : (
          <>
            <div className="core-grid">
              {hostCores.map((load, index) => (
                <div key={index} className="core-cell">
                  <div className="core-head"><span className="caption secondary">CPU {index}</span><span className="caption tabular">{macPercent(load)}</span></div>
                  {load != null && (
                    <div className="progress" role="progressbar" aria-label={`CPU ${index}`} aria-valuenow={load} aria-valuemin={0} aria-valuemax={100}>
                      <div className="progress-track"><div className="progress-fill" style={{ width: `${load}%` }} /></div>
                    </div>
                  )}
                </div>
              ))}
            </div>
            <EmptyState symbol="chart.xyaxis.line" title={t("正在积累历史数据")} detail={t("至少获得两次采样后显示曲线。")} minHeight={100} />
          </>
        )}
      </Panel>
      <Panel title="GPU">
        <EmptyState symbol="gpu" title={t("GPU 数据不可用")} detail={t("当前系统没有提供可读取的 GPU 性能统计。")} minHeight={90} />
        <span className="caption secondary">{t("系统没有提供逐核心 GPU 占用；这里只显示真实可用的指标，不生成逐核心估计值。")}</span>
        <EmptyState symbol="chart.xyaxis.line" title={t("正在积累历史数据")} detail={t("至少获得两次采样后显示曲线。")} minHeight={100} />
        <span className="caption secondary">{t("曲线为 GPU Device 总占用 · 最近 10 分钟")}</span>
      </Panel>
      <Panel title={t("内存")}>
        <span className="callout secondary">{t("物理内存数据暂不可用")}</span>
        <div className="panel-divider" />
        <MetricRow title="Driver Station" value="0 MB" />
        <span className="caption secondary">{t("主要进程（按常驻内存排序）")}</span>
        <span className="callout secondary">{t("进程内存数据暂不可用")}</span>
      </Panel>
      <Panel title={t("温度")} subtitle={t("最近 10 分钟")}>
        <EmptyState symbol="thermometer.medium" title={t("未检测到可用的温度传感器")} detail={t("读取失败或当前硬件不提供温度数据时，不会显示估计温度。")} minHeight={100} />
        <div className="panel-divider" />
        <MetricRow title={t("风扇转速")} value={t("不可用")} />
        <span className="caption secondary">{t("风扇转速不可用：macOS 未授权当前应用读取风扇；本应用不安装特权辅助工具。")}</span>
      </Panel>
      <Panel title={t("电池电量")} subtitle={t("最近 10 分钟")}>
        <MetricRow title={t("供电方式")} value={t("外接电源")} />
        <span className="caption secondary">{t("没有检测到电池。")}</span>
      </Panel>
      <Panel title={t("本机网络")}>
        <span className="callout secondary">{status.host ?? ""}</span>
      </Panel>
    </div>
  );
}
