import { t, registerTranslations } from "../i18n";
import { detectHostOS, type PlatformEnv } from "../platform";
import { isReferenceMode } from "../reference";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { EmptyState } from "../components/EmptyState";
import {
  formatHostMemoryBytes,
  sanitizeHostNetworkInterfaces,
  useHostMonitor,
  type HostMonitorSnapshot,
  type HostNetworkInterface,
  type HostNetworkSample,
  type HostProcessMemorySample,
} from "../hostMonitor";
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
  "Driver Station（本机进程）": "Driver Station (Local Process)",
  "主要进程（按常驻内存排序）": "Top processes (by resident memory)", "进程内存数据暂不可用": "Process memory data unavailable",
  "暂不可用": "Unavailable", "采样失败": "Sampling failed",
  "Driver Station 进程内存采样失败，稍后将自动重试。": "Failed to sample Driver Station process memory. Retrying automatically.",
  "当前平台暂未接入 Driver Station 进程内存采样。": "Driver Station process memory sampling is unavailable on this platform.",
  "温度": "Temperature", "未检测到可用的温度传感器": "No usable temperature sensor found",
  "读取失败或当前硬件不提供温度数据时，不会显示估计温度。": "When reading fails or the hardware reports no temperature data, no estimate is shown.",
  "全部传感器": "All sensors", "风扇转速": "Fan speed", "不可用": "Unavailable",
  "风扇转速不可用：macOS 未授权当前应用读取风扇；本应用不安装特权辅助工具。": "Fan speed is unavailable: macOS does not let this app read fans, and no privileged helper is installed.",
  "风扇转速不可用：当前平台暂未接入风扇转速读取；本应用不安装特权辅助工具。": "Fan speed is unavailable: fan speed reading is not supported on this platform, and no privileged helper is installed.",
  "电池电量": "Battery", "供电方式": "Power source", "外接电源": "On AC power", "没有检测到电池。": "No battery detected.",
  "本机网络": "Local Network", "物理内存": "Physical Memory", "App 内存": "App Memory", "联动内存": "Wired Memory", "已压缩": "Compressed",
  "可用内存": "Available Memory", "SoC 最高温": "SoC max", "电池温度": "Battery", "电量": "Charge",
  "%d 个活动接口": "%d active interfaces", "1 个活动接口": "1 active interface",
  "无活动接口": "No active interfaces",
  "运行中": "Running", "已启用": "Up",
  "本机网络数据暂不可用": "Local network data unavailable",
  "当前平台暂未接入本机网卡采样接口。": "No local network interface sampler is available on this platform.",
  "本机网络采样失败": "Failed to sample local network",
  "暂时无法读取本机网卡信息，稍后将自动重试。": "Could not read local network interfaces. Sampling will retry automatically.",
  "未检测到活动的本机网络接口": "No active local network interfaces detected",
  "当前设备没有已启用且包含 IP 地址的非回环网卡。": "This device currently has no active non-loopback interface with an IP address.",
  "仅显示本机网卡信息；机器人连接目标请在「连接」页查看。": "Shows local host network interfaces only. Check Connection for the robot target address.",
});

/** 真实本机 CPU 采样（0–100 百分比）；与机器人 0x05 的 CoreStatus.cpuCores 严格分离。 */
export interface HostCPUSample {
  systemPercent: number | null;
  corePercentages: number[];
}

export interface MacPageProps extends PageProps {
  /** 仅接受真实本机采样接口的数据；当前壳层未接入本机采样时保持缺省（显示不可用）。 */
  hostCpu?: HostCPUSample | null;
  /** 显式注入本机内存与网络接口采样（测试或外部数据源）；未传入时自动调用 Tauri 本机采样命令。 */
  hostMonitor?: HostMonitorSnapshot | null;
  /** 显式标记本机监测采样失败；未传入时跟随自动轮询状态。 */
  hostMonitorFailed?: boolean;
  /** 测试用平台环境覆盖。 */
  platformEnv?: PlatformEnv;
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

function MetricRow({ title, value, tone }: { title: string; value: string; tone?: "secondary" | "warning" }) {
  const valueClass = tone === "warning"
    ? "tabular warning-text"
    : tone === "secondary"
      ? "tabular secondary"
      : "tabular";
  return <div className="metric-row"><span className="secondary">{title}</span><span className="grow" /><span className={valueClass}>{value}</span></div>;
}

function resolveProcessMemoryView(
  sample: HostProcessMemorySample | null,
  failed: boolean,
): { value: string; tone?: "secondary" | "warning"; hint?: string } {
  if (failed || sample?.status === "error") {
    return {
      value: t("采样失败"),
      tone: "warning",
      hint: t("Driver Station 进程内存采样失败，稍后将自动重试。"),
    };
  }
  if (sample?.status === "available") {
    const formatted = formatHostMemoryBytes(sample.residentBytes);
    if (formatted != null) {
      return { value: formatted };
    }
    return {
      value: t("暂不可用"),
      tone: "secondary",
      hint: t("当前平台暂未接入 Driver Station 进程内存采样。"),
    };
  }
  return {
    value: t("暂不可用"),
    tone: "secondary",
    hint: t("当前平台暂未接入 Driver Station 进程内存采样。"),
  };
}

function resolveNetworkView(
  sample: HostNetworkSample | null,
  failed: boolean,
): {
  kind: "interfaces" | "empty" | "error" | "unavailable";
  subtitle: string;
  interfaces: HostNetworkInterface[];
} {
  if (failed || sample?.status === "error") {
    return { kind: "error", subtitle: t("采样失败"), interfaces: [] };
  }
  if (sample?.status === "available") {
    const interfaces = sanitizeHostNetworkInterfaces(sample.interfaces);
    if (interfaces.length === 0) {
      return { kind: "empty", subtitle: t("无活动接口"), interfaces: [] };
    }
    const subtitle = interfaces.length === 1
      ? t("1 个活动接口")
      : t("%d 个活动接口").replace("%d", String(interfaces.length));
    return { kind: "interfaces", subtitle, interfaces };
  }
  return { kind: "unavailable", subtitle: t("暂不可用"), interfaces: [] };
}

function NetworkEmptyCard({ title, detail }: { title: string; detail: string }) {
  return (
    <div className="net-empty">
      <span className="empty-icon"><Symbol name="network" size={25} weight="light" /></span>
      <span className="empty-title">{title}</span>
      <span className="empty-detail secondary">{detail}</span>
    </div>
  );
}

/** Local host monitoring page — port of MacStatusView. Robot telemetry (`CoreStatus.cpuCores`) and
 *  robot target address (`CoreStatus.host`) must never feed this page. Local process memory and local
 *  network interfaces come exclusively from the host monitor sampler, and explicitly report unavailable
 *  or sampling failure rather than substituting robot data or hardcoded zeros. */
export function MacPage({ hostCpu = null, hostMonitor, hostMonitorFailed, platformEnv }: MacPageProps) {
  const controlled = hostMonitor !== undefined || hostMonitorFailed !== undefined;
  const polled = useHostMonitor(!controlled);
  const snapshot = controlled ? (hostMonitor ?? null) : polled.snapshot;
  const failed = controlled ? Boolean(hostMonitorFailed) : polled.failed;
  const hostOS = platformEnv
    ? detectHostOS(platformEnv)
    : (snapshot?.platform && snapshot.platform !== "unknown"
        ? detectHostOS({ platform: snapshot.platform, referenceMode: isReferenceMode() })
        : detectHostOS());
  const macOS = hostOS === "macos";

  const hostCores = hostCpu ? hostCpu.corePercentages.map(clampHostPercent) : null;
  const systemPercent = hostCpu ? clampHostPercent(hostCpu.systemPercent) : null;
  const cpuSubtitle = hostCores == null
    ? t("不可用")
    : hostCores.length > 0
      ? t("%d 个核心").replace("%d", String(hostCores.length))
      : undefined;

  const processMemoryView = resolveProcessMemoryView(snapshot?.processMemory ?? null, failed);
  const networkView = resolveNetworkView(snapshot?.network ?? null, failed);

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
        <EmptyState symbol="display" title={t("GPU 数据不可用")} detail={t("当前系统没有提供可读取的 GPU 性能统计。")} minHeight={90} />
        <span className="caption secondary">{t("系统没有提供逐核心 GPU 占用；这里只显示真实可用的指标，不生成逐核心估计值。")}</span>
        <EmptyState symbol="chart.xyaxis.line" title={t("正在积累历史数据")} detail={t("至少获得两次采样后显示曲线。")} minHeight={100} />
        <span className="caption secondary">{t("曲线为 GPU Device 总占用 · 最近 10 分钟")}</span>
      </Panel>
      <Panel title={t("内存")}>
        <span className="callout secondary">{t("物理内存数据暂不可用")}</span>
        <div className="panel-divider" />
        <MetricRow
          title={t("Driver Station（本机进程）")}
          value={processMemoryView.value}
          tone={processMemoryView.tone}
        />
        {processMemoryView.hint ? (
          <span className="caption secondary">{processMemoryView.hint}</span>
        ) : null}
        <span className="caption secondary">{t("主要进程（按常驻内存排序）")}</span>
        <span className="callout secondary">{t("进程内存数据暂不可用")}</span>
      </Panel>
      <Panel title={t("温度")} subtitle={t("最近 10 分钟")}>
        <EmptyState symbol="thermometer.medium" title={t("未检测到可用的温度传感器")} detail={t("读取失败或当前硬件不提供温度数据时，不会显示估计温度。")} minHeight={100} />
        <div className="panel-divider" />
        <MetricRow title={t("风扇转速")} value={t("不可用")} />
        <span className="caption secondary">
          {macOS
            ? t("风扇转速不可用：macOS 未授权当前应用读取风扇；本应用不安装特权辅助工具。")
            : t("风扇转速不可用：当前平台暂未接入风扇转速读取；本应用不安装特权辅助工具。")}
        </span>
      </Panel>
      <Panel title={t("电池电量")} subtitle={t("最近 10 分钟")}>
        <MetricRow title={t("供电方式")} value={t("外接电源")} />
        <span className="caption secondary">{t("没有检测到电池。")}</span>
      </Panel>
      <Panel title={t("本机网络")} subtitle={networkView.subtitle}>
        {networkView.kind === "interfaces" ? (
          <div className="net-list">
            {networkView.interfaces.map((iface) => (
              <div key={iface.name} className="net-card">
                <div className="net-head">
                  <span className="net-name mono">{iface.name}</span>
                  <span className={iface.isRunning ? "badge tone-success" : "badge tone-neutral"}>
                    {iface.isRunning ? t("运行中") : t("已启用")}
                  </span>
                </div>
                {iface.ipv4.length > 0 ? (
                  <div className="net-addr-row">
                    <span className="net-proto caption secondary">IPv4</span>
                    <div className="net-addr-list">
                      {iface.ipv4.map((addr) => (
                        <span key={addr} className="net-addr mono tabular">{addr}</span>
                      ))}
                    </div>
                  </div>
                ) : null}
                {iface.ipv6.length > 0 ? (
                  <div className="net-addr-row">
                    <span className="net-proto caption secondary">IPv6</span>
                    <div className="net-addr-list">
                      {iface.ipv6.map((addr) => (
                        <span key={addr} className="net-addr mono tabular">{addr}</span>
                      ))}
                    </div>
                  </div>
                ) : null}
              </div>
            ))}
          </div>
        ) : networkView.kind === "empty" ? (
          <NetworkEmptyCard
            title={t("未检测到活动的本机网络接口")}
            detail={t("当前设备没有已启用且包含 IP 地址的非回环网卡。")}
          />
        ) : networkView.kind === "error" ? (
          <NetworkEmptyCard
            title={t("本机网络采样失败")}
            detail={t("暂时无法读取本机网卡信息，稍后将自动重试。")}
          />
        ) : (
          <NetworkEmptyCard
            title={t("本机网络数据暂不可用")}
            detail={t("当前平台暂未接入本机网卡采样接口。")}
          />
        )}
        <span className="caption secondary">{t("仅显示本机网卡信息；机器人连接目标请在「连接」页查看。")}</span>
      </Panel>
    </div>
  );
}
