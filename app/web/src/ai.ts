// AI CLI Phase 3 desktop control, approval, monitoring & CLI health layer (ADR-0025).
// Strictly invokes the 12 fixed typed Tauri commands in app/src-tauri/src/ai.rs; all safety,
// policy, lease, approval and cutoff decisions remain authoritative in DSCore / CoreBridge.
import { invoke } from "@tauri-apps/api/core";
import { format, registerContextualTranslations, registerTranslations, t } from "./i18n";

export type AIPermissionLevel =
  | "off"
  | "readOnly"
  | "simOnly"
  | "askBeforeAct"
  | "benchTuning"
  | "fullAccess";

export type AIRobotMode = "teleop" | "autonomous" | "test" | "practice";
export type AIArbitration = "physical" | "virtual" | "neutral";
export type AIAuditDecision = "allowed" | "denied" | "failed" | "event";

export interface AIUntrustedText {
  untrusted: true;
  source: string;
  truncated: boolean;
  originalByteCount: number;
  text: string;
}

export interface AIGuardrails {
  allowRealRobot: boolean;
  maxEnableDurationSeconds: number;
  leaseIntervalSeconds: number;
  maxStickMagnitude: number;
  allowedModes: AIRobotMode[];
  allowVirtualInput: boolean;
  allowNT4Write: boolean;
  nt4WritePrefixAllowlist: string[];
  requirePerEnableApproval: boolean;
  allowRestartRobotCode: boolean;
  allowRebootRoboRIO: boolean;
  idleRevokeSeconds: number;
}

export interface AIPolicyAllows {
  attach: boolean;
  read: boolean;
  control: boolean;
  realRobot: boolean;
}

export interface AIPolicyState {
  level: AIPermissionLevel;
  levelSummary: string;
  guardrails: AIGuardrails;
  allows: AIPolicyAllows;
}

/** Exact payload shape accepted by Rust `ai::Policy` (`deny_unknown_fields`, no nulls). */
export interface AIPolicyInput {
  level: AIPermissionLevel;
  guardrails?: AIGuardrails;
}

export interface AIActiveLease {
  id: number;
  mode: AIRobotMode;
  target: string;
  startedAt: number;
  renewalDeadline: number;
  hardStopAt: number;
  requestedDuration: number;
}

export interface AILeaseSummary {
  configuredLevel: AIPermissionLevel;
  effectiveLevel: AIPermissionLevel;
  idleDowngraded: boolean;
  breakerRejectionsInWindow: number;
  activeLease?: AIActiveLease;
  leaseSecondsRemaining?: number;
  hardStopSecondsRemaining?: number;
  idleSecondsRemaining?: number;
  breakerCoolingSecondsRemaining?: number;
}

export interface AISessionInfo {
  id: string;
  client: AIUntrustedText;
}

export interface AIPendingApprovalRequest {
  session: string;
  method: string;
  target: string;
  params: Record<string, unknown>;
  leaseId: number | null;
}

export interface AIPendingApproval {
  id: string;
  request: AIPendingApprovalRequest;
  rawParamsJson?: string | null;
  rawRequestJson?: string | null;
  secondsRemaining: number;
  untrusted: boolean;
}

export interface AIVirtualSlotSample {
  axes: number[];
  buttons: string;
  povs: number[];
}

export interface AIVirtualActiveSlot extends AIVirtualSlotSample {
  slot: number;
}

export interface AIVirtualInputState {
  neutral: boolean;
  activeSlots: AIVirtualActiveSlot[];
}

export interface AIInputHistoryEntry {
  id: number;
  slot: number;
  session: string;
  requested: AIVirtualSlotSample;
  applied: AIVirtualSlotSample;
  sent: AIVirtualSlotSample | null;
}

export interface AINTWriteEntry {
  topic: AIUntrustedText;
  session: string;
  untrusted: boolean;
  before: unknown;
  after: unknown;
}

export interface AILastEnd {
  leaseId?: number;
  reason?: string;
}

export interface AISafetySummary {
  enabled: boolean;
  connected: boolean;
  mode: number;
  lease: AIActiveLease | null;
  lastEnd: AILastEnd | null;
  virtualInput: AIVirtualInputState;
  globalStopReady: boolean;
  estop: boolean;
  remoteEstop: boolean;
  watchdogHealthy: boolean;
  monitored: boolean;
  loopback: boolean;
  paused: boolean;
}

export interface AISnapshot {
  policy: AIPolicyState;
  lease: AILeaseSummary;
  paused: boolean;
  sessions: AISessionInfo[];
  listening: boolean;
  owner: string | null;
  lastCommand: string | null;
  lastStop: string | null;
  pending: AIPendingApproval[];
  target: string | null;
  safety: AISafetySummary;
  virtualInput: AIVirtualInputState;
  inputHistory: AIInputHistoryEntry[];
  ntWrites: AINTWriteEntry[];
  arbitration: AIArbitration;
}

export interface AIAuditRecord {
  seq: number;
  time: number;
  session: string;
  action: string;
  params: unknown;
  decision: AIAuditDecision;
  errorCode?: string;
  reason?: string;
}

export interface AIAuditPage {
  records: AIAuditRecord[];
  nextBefore: number | null;
}

export interface AIAuditExport {
  jsonl: string;
  nextBefore: number | null;
}

export interface AICLIHealthReport {
  installed: boolean;
  binaryAvailable: boolean;
  onPath: boolean;
  shadowed: boolean;
  healthy: boolean;
  pathIssue: string | null;
  listening: boolean;
  tokenReady: boolean;
  authenticatedSessions: number;
}

export interface AIHostError {
  code: string;
  reason: string;
  missing?: string;
  action?: AIActionKind;
}

export type AIResult<T> =
  | { ok: true; data: T }
  | { ok: false; error: AIHostError };

export const AI_COMMANDS = [
  "ai_snapshot",
  "ai_policy_update",
  "ai_listen",
  "ai_decide",
  "ai_pause",
  "ai_resume",
  "ai_cutoff",
  "ai_audit_page",
  "ai_audit_export",
  "ai_cli_health",
  "ai_cli_install",
  "ai_cli_uninstall",
] as const;

export const AI_LEVELS: readonly AIPermissionLevel[] = [
  "off",
  "readOnly",
  "simOnly",
  "askBeforeAct",
  "benchTuning",
  "fullAccess",
];

/** Levels permitted by Phase 3 desktop host (ADR-0025 §1; simulation-only ceiling). */
export const AI_PHASE3_ENABLED_LEVELS: ReadonlySet<AIPermissionLevel> = new Set([
  "off",
  "readOnly",
  "simOnly",
  "askBeforeAct",
]);

export const AI_MODES: readonly AIRobotMode[] = ["teleop", "autonomous", "test", "practice"];

export const AI_GUARDRAIL_LIMITS = {
  maxEnableDurationMin: 0,
  maxEnableDurationMax: 3600,
  leaseIntervalMin: 0.05,
  leaseIntervalMax: 60,
  maxStickMagnitudeMin: 0,
  maxStickMagnitudeMax: 1,
  idleRevokeMin: 1,
  idleRevokeMax: 86400,
  maxWritePrefixes: 64,
  maxWritePrefixBytes: 128,
} as const;

export const AI_STALE_ACTIVE_MS = 4000;
export const AI_STALE_IDLE_MS = 7000;
export const AI_APPROVAL_TTL_SECONDS = 30;
export const AI_APPROVAL_MAX_RAW_BYTES = 65536;

// Bilingual UI table (Chinese source -> English). Loaded alongside ai.ts so StatusBar,
// Sidebar, and AIControlPage stay zero-CJK in English mode.
registerTranslations({
  // Navigation & persistent status badge
  "AI 控制与权限": "AI Control & Permissions",
  "AI 已关闭": "AI Off",
  "AI 检测中": "AI Checking",
  "AI 异常": "AI Error",
  "AI 切断失败": "AI Cutoff Failed",
  "AI 暂停失败": "AI Pause Failed",
  "AI 停机中": "AI Stopping",
  "AI 快照过期": "AI Stale",
  "AI 已暂停": "AI Paused",
  "AI 熔断冷却": "AI Cooldown",
  "AI 控车中": "AI Controlling",
  "AI 控车中 · %@s": "AI Controlling · %@s",
  "AI 待审批 · %d": "AI Approval · %d",
  "AI 已接入 · %d": "AI Connected · %d",
  "AI 监听中 · %@": "AI Listening · %@",
  "AI 未监听 · %@": "AI Idle · %@",
  "点击打开「AI 控制与权限」": "Click to open AI Control & Permissions",
  "AI 状态：%@": "AI status: %@",

  // Permission levels
  "关闭": "Off",
  "只读": "Read-Only",
  "仅仿真": "Sim-Only",
  "逐次审批": "Ask-Before-Act",
  "台架调参": "Bench-Tuning",
  "完全访问": "Full-Access",
  "关闭本机 AI 接口，拒绝一切 CLI 接入与监听。": "Closes the local AI interface and refuses all CLI connections.",
  "可读取状态、控制台、日志与 NT4；不允许任何控制或写入。": "Allows reading status, console, logs, and NT4; blocks all control and writes.",
  "仅允许控制显式配置的本机回环仿真器（127.0.0.1），严禁真机。": "Controls only an explicitly configured 127.0.0.1 loopback simulator; real robots are blocked.",
  "本阶段仅限仿真；每次切模式、使能、虚拟输入和 NT4 写入均需人工确认。": "Simulation-only in Phase 3; mode changes, enables, virtual input, and NT4 writes require human approval.",
  "面向真机架空调参的短租约限幅档位；本阶段未开放真机 AI 控制。": "Short-lease clamped real-robot bench tuning; locked in Phase 3 (simulation only).",
  "面向真机落地的全模式高权限档位；本阶段未开放真机 AI 控制。": "Full real-robot control; locked in Phase 3 (simulation only).",
  "本阶段仅限仿真": "Simulation only in Phase 3",
  "已锁定": "Locked",

  // Modes
  "遥控（Teleop）": "Teleop",
  "自动（Autonomous）": "Autonomous",
  "测试（Test）": "Test",
  "练习赛（Practice）": "Practice",
  "桌面 AI 控制子集不含单机练习赛": "Single-DS Practice is excluded from Phase 3 desktop AI control",

  // Top emergency bar & status
  "紧急控制与实时租约": "Emergency Controls & Live Lease",
  "所有权限调整、监听启动、人工审批与恢复均需明确人工操作。": "Every policy change, listener start, approval, and resume requires explicit human action.",
  "当前档位": "Configured Level",
  "生效档位": "Effective Level",
  "活跃会话": "Active Sessions",
  "监听状态": "Listener",
  "监听中": "Listening",
  "未监听": "Not Listening",
  "控制状态": "Control State",
  "AI 使能中": "AI Enabled",
  "未使能": "Disabled",
  "已暂停": "Paused",
  "目标对端": "Target Peer",
  "未连接": "Disconnected",
  "租约持有人": "Lease Owner",
  "无": "None",
  "最近指令": "Last Command",
  "最近停机": "Last Stop",
  "启动本机监听": "Start Local Listener",
  "暂停 AI": "Pause AI",
  "恢复 AI": "Resume AI",
  "紧急切断 AI": "Emergency Cutoff AI",
  "立即失能并冻结后续 AI 控制，保留当前策略与只读会话。": "Immediately disables the robot and freezes AI control while keeping policy and read-only sessions.",
  "在失能、空闲且安全门就绪后，恢复被暂停的 AI 控制。": "Resumes paused AI control once disabled, idle, and safety gates are ready.",
  "立即失能、清零虚拟输入、断开全部 CLI 会话、关闭监听并重置为「关闭」。不会复位急停锁存。":
    "Immediately disables the robot, zeroes virtual inputs, closes all CLI sessions and the listener, and resets level to Off. Does not reset E-Stop.",
  "请先选择高于「关闭」的权限档位并应用策略，再启动本机监听。": "Select and apply a level above Off before starting the local listener.",
  "本机 IPC 监听器已在运行。": "The local IPC listener is already running.",
  "启动受保护的本机 IPC 监听器，允许本机 CLI 握手接入。": "Starts the protected local IPC listener so local CLI sessions can authenticate.",

  // Lease / idle countdowns
  "当前无活跃控制租约": "No active control lease",
  "活跃租约 #%d · %@ · %@": "Active lease #%d · %@ · %@",
  "续约倒计时": "Renewal Lease",
  "硬停上限": "Hard Stop",
  "空闲自动撤权": "Idle Auto-Revoke",
  "熔断冷却倒计时": "Circuit Breaker Cooldown",
  "剩余 %@ 秒": "%@ s left",
  "剩余 %@": "%@ left",
  "已到期": "Expired",

  // Exception banners
  "无法读取 AI 桌面宿主状态": "Unable to read AI desktop host state",
  "AI 监控快照已过期": "AI monitoring snapshot is stale",
  "快照超过 %d 秒未刷新（或连续刷新失败）。在恢复最新数据前，已禁止放宽权限、启动监听、恢复控制与批准操作；您仍可随时暂停或紧急切断。":
    "Snapshot has not refreshed for over %d seconds (or failed repeatedly). Relaxing policy, starting listener, resuming, and approving are blocked until fresh data arrives; Pause and Emergency Cutoff stay available.",
  "重试加载": "Retry",
  "立即刷新": "Refresh Now",
  "操作被拒绝": "Action Refused",
  "紧急切断失败": "Emergency Cutoff Failed",
  "暂停 AI 失败": "Pause AI Failed",
  "紧急切断请求未获宿主确认（%@）。请勿假定 AI 已切断，请重试「紧急切断 AI」或使用全局急停键。":
    "Emergency cutoff was not confirmed by the host (%@). Do not assume AI is cut off; retry Emergency Cutoff AI or use the global E-Stop key.",
  "暂停 AI 请求未获宿主确认（%@）。请勿假定 AI 已暂停，请重试「暂停 AI」或直接点击「紧急切断 AI」。":
    "Pause AI was not confirmed by the host (%@). Do not assume AI is paused; retry Pause AI or click Emergency Cutoff AI directly.",
  "正在执行停机操作": "Stop Operation in Progress",
  "正在等待宿主确认暂停或紧急切断；确认前已阻止冲突的普通控制与审批操作，您仍可随时再次点击「紧急切断 AI」。":
    "Waiting for the host to confirm Pause or Emergency Cutoff. Conflicting control and approval actions are blocked until confirmed; Emergency Cutoff AI remains available.",
  "忽略": "Dismiss",
  "重试风暴熔断冷却中": "Retry-storm circuit breaker active",
  "短时间连续触发拒绝（窗口内 %d 次），当前冷却剩余 %@ 秒。期间控制请求将被自动拦截。":
    "Repeated rejections triggered cooldown (%d in window), %@ s remaining. Control requests are blocked until cooldown ends.",
  "已触发空闲自动撤权": "Idle auto-revoke active",
  "配置档位为「%@」，但因长时间空闲已自动降级为「%@」。如需恢复，请在失能空闲状态下重新应用策略。":
    "Configured level is %@, automatically downgraded to %@ after inactivity. Re-apply policy while disabled and idle to restore.",
  "当前连接不满足仿真 AI 控制条件": "Connection does not meet simulation AI control requirements",
  "Phase 3 桌面 AI 控制仅允许 NI 协议并显式连接 127.0.0.1 本机回环仿真器（且不能依赖自动发现、主机别名或探针豁免）。":
    "Phase 3 desktop AI control requires the NI protocol explicitly connected to 127.0.0.1 loopback simulator (auto-discovery, host aliases, and probe exemptions do not qualify).",
  "已配置为「%@」，但本机监听尚未启动": "Configured as %@, but local listener is not started",
  "桌面端启动或切换策略后不会自动开放 IPC 端口。确认安全护栏无误后，请点击上方「启动本机监听」。":
    "The desktop host never opens the IPC listener automatically. Review guardrails, then click Start Local Listener above.",

  // Physical safety floor
  "不可关闭的物理安全底线": "Non-Disableable Physical Safety Floor",
  "以下安全门由 DSCore 与 CoreBridge 强制裁决，AI 无法修改策略、关闭护栏、伪造审批或复位急停。":
    "Enforced by DSCore and CoreBridge. AI cannot modify policy, disable guardrails, forge approvals, or reset E-Stop.",
  "全局急停监听": "Global E-Stop Listener",
  "看门狗心跳": "UI Heartbeat Watchdog",
  "急停锁存状态": "E-Stop Latch",
  "生命周期与目标核验": "Lifecycle & Target Check",
  "已就绪": "Ready",
  "未就绪": "Not Ready",
  "正常": "Healthy",
  "异常冻结": "Tripped / Frozen",
  "无急停": "Clear",
  "本地急停锁存": "Local E-Stop Latched",
  "远端急停上报": "Remote E-Stop Reported",
  "本地 + 远端急停": "Local + Remote E-Stop",
  "生命周期监视正常": "Lifecycle Monitor Active",
  "生命周期监视不可用": "Lifecycle Monitor Unavailable",
  "本机回环已核验": "Loopback Verified (127.0.0.1)",
  "非回环或未连接": "Non-Loopback or Disconnected",
  "前往权限与帮助": "Open Permissions & Help",

  // Pending approvals
  "人工审批队列": "Human Approval Queue",
  "逐次审批模式或「每次使能前确认」开启时，高风险操作会在此等待人工确认。批准签发的短令牌仅留存在宿主内存中，绝不显示或回传。":
    "Under Ask-Before-Act or Per-Enable Approval, actions wait here for human confirmation. Single-use tokens remain strictly in host memory and are never displayed.",
  "当前没有待审批操作": "No pending approval requests",
  "当 CLI 发起需要确认的动作时，审批卡片会立即出现在此处并开始 30 秒倒计时。":
    "Approval cards appear here immediately with a 30-second countdown when the CLI requests an action.",
  "不可信请求参数": "Untrusted Parameters",
  "审批已过期": "Approval Expired",
  "会话": "Session",
  "目标": "Target",
  "租约": "Lease",
  "动作": "Action",
  "参数详情（不可信原始文本）": "Request Parameters (Untrusted Plain Text)",
  "原始参数（精确无损）": "Exact Raw Parameters",
  "完整绑定请求": "Full Bound Request",
  "仅看参数": "Params Only",
  "展开全部": "Expand All",
  "收起高度": "Collapse Height",
  "复制原文": "Copy Raw",
  "大整数精确保留": "Exact 64-bit Int Preserved",
  "无法核对完整参数，已禁止批准": "Cannot Verify Exact Parameters — Approval Blocked",
  "宿主未提供原始绑定参数（rawParamsJson），无法排除截断或大整数精度丢失风险；请拒绝或紧急切断。":
    "Host did not provide raw bound parameters (rawParamsJson), so truncation or large-integer precision loss cannot be ruled out; reject or cut off instead.",
  "原始绑定参数 JSON 格式无效或嵌套过深，无法安全核对；已禁止批准，请拒绝或紧急切断。":
    "Raw bound parameter JSON is malformed or exceeds nesting limits and cannot be safely inspected; approval is blocked.",
  "原始参数超出前端安全核对上限（%d B），为防卡顿与截断已禁止批准；请拒绝或紧急切断。":
    "Raw parameters exceed the safe inspection limit (%d B); approval is blocked to prevent truncation or lag.",
  "展示字段与后端原始绑定请求不一致，已禁止批准；请拒绝或紧急切断。":
    "Displayed fields do not match the backend bound request; approval is blocked.",
  "%d 字节 · %d 字符": "%d B · %d chars",
  "批准一次": "Approve Once",
  "拒绝": "Reject",
  "紧急切断": "Cutoff",
  "该审批已过期或快照已过期，无法批准。": "Cannot approve because this request or the snapshot has expired.",
  "正在执行暂停或紧急切断，已阻止批准操作。": "Pause or emergency cutoff is in progress; approval is blocked.",
  "当前处于暂停、实体手柄接管或安全门未就绪状态，无法批准。": "Cannot approve while paused, under physical takeover, or blocked by safety gates.",
  "快照未就绪": "Snapshot unavailable",

  // Policy & guardrails
  "权限档位与安全护栏": "Permission Level & Guardrails",
  "选择档位并微调护栏后，点击「应用权限策略」生效。放宽权限仅限失能空闲态；收紧权限立即生效并同步失能。":
    "Choose a level and tune guardrails, then click Apply Policy. Relaxations require disabled idle state; tightenings apply immediately and disable first.",
  "权限档位": "Permission Level",
  "安全护栏": "Safety Guardrails",
  "允许控制真机": "Allow Real Robot Control",
  "本阶段禁止真机": "Real Robot Blocked (Phase 3)",
  "关闭时强制锁定本机回环目标；Phase 3 未开放真机 AI 控制。": "Locks control to local loopback only; real-robot AI control is disabled in Phase 3.",
  "单次使能时长上限（秒）": "Max Single Enable Duration (s)",
  "范围 0–3600 秒；0 表示不允许使能。": "Range 0–3600 s; 0 blocks enabling.",
  "心跳续约周期（秒）": "Dead-Man Lease Interval (s)",
  "范围 0.05–60 秒；超时未续约立即自动失能。": "Range 0.05–60 s; auto-disables immediately if missed.",
  "虚拟摇杆输出限幅": "Virtual Stick Output Clamp",
  "服务端在进入控制环前硬裁剪，不信任 AI 自报幅值。": "Hard-clamped by host before entering the control loop.",
  "允许的模式白名单": "Allowed Robot Modes",
  "允许发送虚拟手柄输入": "Allow Virtual Joystick Input",
  "允许 AI 注入摇杆轴、按键与 POV（0.5 秒无刷新自动归零）。": "Allows AI axes, buttons, and POVs (auto-zeroes after 0.5 s idle).",
  "允许写入 NT4 调参数据": "Allow NT4 Tuning Writes",
  "允许按主题前缀白名单写入机器人侧 NetworkTables 调参键。": "Allows writing robot-side NetworkTables topics matching the prefix allowlist.",
  "NT4 写入主题前缀白名单": "NT4 Write Prefix Allowlist",
  "留空表示不限主题；最多 64 条，单条不超过 128 字节。": "Leave empty for unrestricted topics; up to 64 prefixes, 128 UTF-8 bytes each.",
  "输入前缀，例如 /Tuning/": "Enter prefix, e.g. /Tuning/",
  "添加前缀": "Add Prefix",
  "移除": "Remove",
  "当前不限 NT4 写入主题": "Unrestricted NT4 write topics",
  "每次使能前二次人工确认": "Require Approval Before Every Enable",
  "即使在「仅仿真」档位，也要求每次使能前经过人工审批。": "Requires human approval before each enable even in Sim-Only mode.",
  "高危维护操作（本阶段硬禁用）": "High-Risk Maintenance (Disabled in Phase 3)",
  "允许重启机器人代码（Restart Robot Code）": "Allow Restart Robot Code",
  "允许重启主控（Reboot roboRIO）": "Allow Reboot roboRIO",
  "本阶段禁用": "Disabled in Phase 3",
  "空闲自动撤权时长（秒）": "Idle Auto-Revoke Timeout (s)",
  "范围 1–86400 秒（不可关闭）；超时自动降回「只读」或「关闭」。": "Range 1–86400 s (cannot be disabled); drops back to Read-Only or Off.",
  "将放宽权限（需失能、无实体输入且安全门就绪）": "Relaxes policy (requires disabled, idle, and safety gates ready)",
  "将收紧权限（立即生效；若使能中将先同步失能）": "Tightens policy (takes effect immediately; disables first if enabled)",
  "未修改": "No pending edits",
  "有未应用的策略修改": "Unapplied policy changes",
  "生效策略已变更，可点击「还原」同步最新值。": "Live policy changed externally; click Revert to sync.",
  "恢复档位默认": "Reset to Level Preset",
  "应用权限策略": "Apply Policy",
  "正在提交…": "Submitting…",

  // Validation errors
  "单次使能时长上限必须在 0 到 3600 秒之间。": "Max enable duration must be between 0 and 3600 seconds.",
  "心跳续约周期必须在 0.05 到 60 秒之间。": "Lease interval must be between 0.05 and 60 seconds.",
  "虚拟摇杆限幅必须在 0% 到 100% 之间。": "Virtual stick clamp must be between 0% and 100%.",
  "空闲自动撤权时长必须在 1 到 86400 秒之间。": "Idle auto-revoke timeout must be between 1 and 86400 seconds.",
  "NT4 前缀白名单最多 64 条。": "NT4 prefix allowlist supports at most 64 entries.",
  "单条 NT4 前缀不能为空且不能超过 128 字节。": "Each NT4 prefix must be non-empty and at most 128 UTF-8 bytes.",
  "该前缀已存在。": "That prefix is already in the allowlist.",

  // Live sessions & monitoring
  "实时会话与控制仲裁": "Live Sessions & Arbitration",
  "已认证的本机 CLI 会话与当前实体/虚拟输入优先级。客户端名称均为不可信外部文本。":
    "Authenticated local CLI sessions and live physical/virtual input priority. Client names are untrusted text.",
  "已认证会话（%d）": "Authenticated Sessions (%d)",
  "暂无已认证的 AI CLI 会话": "No authenticated AI CLI sessions",
  "启动本机监听后，通过随包 CLI 完成令牌握手的会话会实时显示在这里。":
    "Sessions that authenticate with the local IPC token appear here once listening.",
  "当前持有人": "Active Owner",
  "只读 / 空闲": "Read-Only / Idle",
  "不可信文本": "Untrusted",
  "已截断 · 原始 %d B": "Truncated · %d B raw",
  "实体输入仲裁": "Input Arbitration",
  "实体手柄接管中（人工优先）": "Physical Takeover (Human Priority)",
  "AI 虚拟输入生效中": "AI Virtual Input Active",
  "中性 / 无活跃输入": "Neutral / Idle",
  "检测到实体手柄输入，所有 AI 虚拟输入已立即归零并中断。解除实体输入后不会自动恢复原租约。":
    "Physical joystick input detected; all AI virtual inputs were immediately zeroed and aborted. Releasing sticks never auto-resumes the prior lease.",
  "当前由 AI 控制租约注入限幅后的虚拟手柄输入；任意实体手柄动作、暂停或急停都会立刻接管。":
    "Active AI lease is injecting clamped virtual joystick input; any physical input, pause, or E-Stop overrides immediately.",
  "当前全部 6 个虚拟手柄槽位均为中性值。": "All 6 virtual joystick slots are currently neutral.",
  "当前活跃虚拟槽位": "Active Virtual Slots",
  "槽位 %d": "Slot %d",
  "轴": "Axes",
  "按键": "Buttons",
  "无按键": "None",
  "POV": "POV",

  // Virtual input history comparison
  "虚拟输入对照（原始 / 限幅 / 实发）": "Virtual Input Comparison (Raw / Clamped / Sent)",
  "对比 AI 请求的原始值、服务端限幅后应用值与 UDP 实际发出帧的 NI 解码值（最近 32 条，按新到旧）。":
    "Compares raw AI request, host-clamped applied values, and NI-decoded values actually transmitted over UDP (last 32, newest first).",
  "暂无虚拟输入记录": "No virtual input history yet",
  "AI 注入虚拟手柄输入后，这里会并排显示原始请求、限幅裁剪和实发结果。":
    "Once AI injects virtual joystick input, raw, clamped, and transmitted values appear side-by-side here.",
  "编号 / 槽位": "ID / Slot",
  "AI 原始值": "AI Requested",
  "服务端限幅值": "Host Clamped",
  "实际发送值（NI 解码）": "Actual Sent (NI)",
  "已限幅": "Clamped",
  "未观测到发送": "Not Observed on Wire",
  "未观测到发送表示尚未捕获到成功出帧，不代表机器人已收到或确认。":
    "Not observed on wire means no transmitted frame was captured yet; sent values still do not imply robot confirmation.",

  // NT4 writes
  "NT4 调参写入历史": "NT4 Tuning Write History",
  "列出宿主实际发往本机仿真 NT4 的调参写入（最近 32 条，按新到旧）；主题与字符串均按不可信文本展示。":
    "Lists recent NT4 tuning writes sent by the host (last 32, newest first); topics and strings are rendered as untrusted plain text.",
  "暂无 NT4 写入记录": "No NT4 write history yet",
  "当 AI 通过白名单写入调参键时，这里会对比写入前后的取值。":
    "When AI writes allowlisted tuning keys, before and after values appear here.",
  "主题（不可信）": "Topic (Untrusted)",
  "写入前": "Before",
  "写入后（已发送）": "After (Sent)",
  "未知": "Unknown",
  "仅记录宿主已发出的值，不保证机器人程序已采纳。": "Records values transmitted by the host; does not guarantee robot acceptance.",

  // Audit log & export
  "审计日志与 JSONL 导出": "Audit Log & JSONL Export",
  "按追加序号降序分页读取本地 JSONL 审计日志。日志内容与参数均为不可信文本，导出绝不包含会话凭据。":
    "Paginates local JSONL audit records by descending sequence. Log fields are untrusted plain text; exports never include session tokens.",
  "每页条数": "Page Size",
  "%d 条 / 页": "%d / page",
  "刷新日志": "Refresh Log",
  "导出当前页 JSONL": "Export Page JSONL",
  "正在导出…": "Exporting…",
  "上一页（较新）": "Previous (Newer)",
  "下一页（更早）": "Next (Older)",
  "第 %d 页 · 本页 %d 条": "Page %d · %d records",
  "已到末页": "End of log",
  "还有更早记录": "More older records",
  "序号": "Seq",
  "时间": "Time",
  "判定": "Decision",
  "错误 / 原因": "Error / Reason",
  "参数（不可信）": "Params (Untrusted)",
  "暂无审计记录": "No audit records yet",
  "启动本机监听或执行 AI 操作后，审计记录会按序号倒序展示在这里。":
    "Audit records appear here in descending sequence after starting the listener or running AI actions.",
  "本地审计目录尚未初始化（首次启动本机监听后自动创建）。":
    "The local audit log is not initialized yet (created automatically when the local listener first starts).",
  "审计日志读取失败": "Failed to load audit log",
  "放行": "Allowed",
  "失败": "Failed",
  "事件": "Event",
  "已导出 %d 行 JSONL（%d 字节）": "Exported %d JSONL lines (%d bytes)",
  "已保存到本地文件": "Saved to local file",
  "已触发浏览器/WebView 下载": "Download triggered",
  "已生成 JSONL（可复制或另存）": "JSONL ready (copy or save below)",
  "复制 JSONL": "Copy JSONL",
  "已复制": "Copied",
  "展开预览": "Show Preview",
  "收起预览": "Hide Preview",
  "清空导出预览": "Clear Export",
  "当前页没有可导出的审计记录。": "This page has no audit records to export.",

  // CLI install & health check
  "CLI 安装与健康检查": "CLI Installation & Health Check",
  "在 ~/.local/bin 管理指向随包 MatchSticksDriverStaionCLI 的 msds-ai-cli 符号链接，不修改 shell 启动脚本或系统注册表。":
    "Manages the ~/.local/bin/msds-ai-cli symlink pointing to the bundled MatchSticksDriverStaionCLI without modifying shell rc files or registry.",
  "重新检查": "Re-check",
  "安装 CLI 链接": "Install CLI Link",
  "卸载 CLI 链接": "Uninstall CLI Link",
  "CLI 状态健康": "CLI Healthy",
  "CLI 需要处理": "CLI Needs Attention",
  "CLI 检查失败": "CLI Check Failed",
  "CLI 状态已过期": "CLI Status Stale",
  "旧数据（刷新失败）": "Stale (Refresh Failed)",
  "最近一次 CLI 健康检查失败，下方展示的是此前缓存的旧数据，可能与当前监听状态不一致；请点击「重新检查」刷新。":
    "The latest CLI health check failed. Values shown below are stale cached data and may not reflect the current listener state; click Re-check to refresh.",
  "尚未检查": "Not Checked",
  "随包 CLI 二进制": "Bundled CLI Binary",
  "可用": "Available",
  "缺失或不可信": "Missing or Untrusted",
  "受管符号链接": "Managed Symlink",
  "已安装": "Installed",
  "未安装": "Not Installed",
  "路径异常": "Path Issue",
  "受管路径诊断": "Managed Path Issue",
  "~/.local/bin/msds-ai-cli 已被普通文件占用，宿主不会覆盖非托管文件；请先手动核查并移走该文件，再安装 CLI 链接。":
    "~/.local/bin/msds-ai-cli is occupied by a regular file. The host refuses to overwrite unmanaged files; inspect and move or remove it manually before installing.",
  "~/.local/bin/msds-ai-cli 指向其他程序或旧版路径，宿主不会覆盖或卸载外部符号链接；请手动移除后再重新安装。":
    "~/.local/bin/msds-ai-cli points to another target or stale path. The host refuses to overwrite or delete foreign symlinks; remove it manually before reinstalling.",
  "~/.local 或 ~/.local/bin 目录权限不安全或属主不匹配（须由当前用户拥有且不含组/其他用户写权限）；请修正目录权限后重试。":
    "~/.local or ~/.local/bin has unsafe permissions or owner mismatch (must be owned by the current user without group/other write bits); fix directory permissions and retry.",
  "用户主目录或 ~/.local/bin 路径包含符号链接重定向或无法安全访问，宿主已拒绝管理该路径。":
    "Home directory or ~/.local/bin contains symlink redirection or cannot be safely opened; the host refuses to manage this path.",
  "受管 CLI 路径异常（%@），宿主已拒绝安装或卸载。": "Managed CLI path issue (%@); the host refuses install/uninstall.",
  "位于 PATH 中": "On PATH",
  "是": "Yes",
  "否": "No",
  "PATH 同名遮蔽": "PATH Shadowing",
  "存在前置同名程序": "Shadowed by Earlier Binary",
  "无遮蔽": "Not Shadowed",
  "IPC 监听": "IPC Listener",
  "令牌文件": "Session Token",
  "凭据一致": "Token Verified",
  "会话计数": "Authenticated Sessions",
  "~/.local/bin 尚未加入当前 PATH，请手动在终端配置中添加该目录（宿主不会改动您的启动脚本）。":
    "~/.local/bin is not currently in PATH. Add it to your shell profile manually (the host never edits shell startup files).",
  "PATH 中存在先于 ~/.local/bin 的同名 msds-ai-cli，可能遮蔽本应用管理的版本。":
    "Another msds-ai-cli appears earlier in PATH than ~/.local/bin and may shadow the managed symlink.",
  "当前构建未找到可信的随包 CLI 二进制，无法安装符号链接。":
    "No trusted bundled CLI binary was found next to this app; installation is unavailable.",
  "由于 CLI 路径检查失败，下方仅回退展示监控快照中的监听与会话数（令牌状态未知）。":
    "CLI path inspection failed; showing fallback listener and session count from snapshot below (token status unknown).",
  "健康报告仅用于诊断，不授予任何 AI 控制权限。": "Health reports are diagnostic only and never grant AI control permissions.",

  // Error codes
  "策略拒绝": "Denied by Policy",
  "审批未通过": "Rejected by Approval",
  "安全门拦截": "Blocked by Safety Gate",
  "超出限制": "Exceeded Limit",
  "人工中止": "Aborted by Human",
  "停机请求中止": "Aborted by Stop Request",
  "超时自动失能": "Timeout Auto-Disabled",
  "触发限流熔断": "Rate Limited",
  "参数无效": "Invalid Argument",
  "协议不匹配": "Protocol Mismatch",
  "未授权": "Unauthorized",
  "未找到": "Not Found",
  "服务不可用": "Unavailable",
  "操作超时": "Timeout",
  "文件损坏": "Corrupt File",
  "文件读写失败": "I/O Error",
  "方法不存在": "Method Not Found",
  "内部错误": "Internal Error",
  "通信异常": "IPC Error",
  "网络异常": "Network Error",
  "响应格式异常": "Invalid Host Response",
  "状态冲突": "State Conflict",

  // Specific error & stop reasons
  "仅受信任的本地打包主窗口可执行 AI 管理操作（开发服务器或外部页面已被后端安全拦截）。":
    "Only the trusted bundled main desktop window may manage AI controls (dev server or external origins are blocked).",
  "桌面 AI 宿主当前不可用或审计/监听尚未初始化。": "Desktop AI host is currently unavailable, or audit/listener initialization failed.",
  "当前存在使能、实体手柄输入、活跃租约、待审批或联机占用，放宽权限或恢复控制必须在完全失能空闲时进行。":
    "Relaxing policy or resuming requires the robot to be disabled and idle (no physical input, active lease, pending approval, or room lock).",
  "本阶段仅开放仿真权限，拒绝台架调参、完全访问、真机控制与重启类授权。":
    "Phase 3 permits simulation levels only; Bench-Tuning, Full-Access, real-robot, and reboot/restart authorizations are rejected.",
  "全局停机监听、生命周期监视、看门狗或急停门禁未全部就绪，无法开放或恢复控制权限。":
    "Global stop listener, lifecycle monitor, watchdog, or E-Stop safety gates are not all ready; cannot grant or resume control.",
  "当前处于暂停、实体介入、安全门未就绪或非控制档位，无法批准该操作。":
    "Cannot approve while paused, under physical intervention, blocked by safety gates, or below a control level.",
  "审批条目不存在、已过期或已被撤销。": "Approval request does not exist, has expired, or was invalidated.",
  "审批队列已满（最多 16 条）。": "Approval queue is full (maximum 16 entries).",
  "未找到可信的随包 CLI 二进制文件，无法执行安装。": "Bundled CLI binary is missing or untrusted; installation refused.",
  "受保护 CLI 路径检查未通过：~/.local/bin 目录权限不安全、存在同名普通文件或指向其他位置的旧符号链接；宿主不会覆盖原文件。":
    "Protected CLI path check failed: ~/.local/bin permissions are unsafe, a regular file occupies the target, or a foreign symlink exists; host refuses to overwrite.",
  "当前无法恢复（策略已关闭或实体手柄仍处于输入状态）。": "Cannot resume right now (policy is Off or physical joystick input is active).",
  "宿主收到无效参数或包含未允许字段。": "Host received invalid arguments or unsupported fields.",
  "分页参数无效（limit 须为 1–100，before 须为正整数）。": "Invalid pagination arguments (limit must be 1–100, before must be a positive integer).",
  "目标不是显式配置的 127.0.0.1 本机回环对端。": "Target is not an explicitly verified 127.0.0.1 loopback peer.",
  "机器人程序未就绪。": "Robot code is not running.",
  "当前控制权被其他操作占用。": "Control is currently occupied.",
  "系统生命周期监视不可用。": "System lifecycle monitoring is unavailable.",
  "未收到合法的宿主响应数据，已按安全失败处理。": "Host returned malformed or empty data; treated as fail-closed.",
  "与桌面后端的 IPC 调用失败。": "IPC call to the desktop backend failed.",
  "与桌面宿主的连接中断或发生网络错误。": "Connection to the desktop host was interrupted or encountered a network error.",
  "正在执行暂停或紧急切断，已阻止冲突的控制操作。": "Pause or emergency cutoff is in progress; conflicting control actions are blocked.",
  "已有控制操作正在提交，请等待当前请求完成。": "Another control action is already in flight; wait for it to finish.",
  "等待桌面宿主响应超时，状态尚未确认。": "Timed out waiting for the desktop host response; state is unconfirmed.",
  "该操作已被更新的停机请求取代。": "This action was superseded by a newer stop request.",
  "导出的审计日志记录与当前屏幕展示的记录不一致（日志可能已轮转或发生变化），已取消导出；请先刷新日志后重试。":
    "Exported audit records do not match the records currently shown on screen (the log may have rotated or changed); export aborted. Refresh the log and try again.",

  // Stop reasons
  "人工暂停": "Paused by human",
  "紧急切断停机": "Emergency cutoff",
  "策略收紧自动停机": "Policy tightened",
  "人工介入（暂停或实体手柄）": "Human intervention (pause or physical stick)",
  "操作员失能": "Disabled by operator",
  "租约超时自动失能": "Lease expired",
  "空闲自动撤权停机": "Idle auto-revoke",
  "熔断触发停机": "Circuit breaker tripped",
  "会话断开自动停机": "CLI session disconnected",
  "审计写入失败紧急切断": "Audit write failure cutoff",
  "审批等待期间连接断开": "Disconnected while awaiting approval",
  "持有者主动失能": "Disabled by lease owner",
  "其他会话停机请求": "Disabled by stop request",
  "机器人通信断开": "Robot disconnected",
  "系统生命周期事件失能": "Lifecycle event disable",

  // Compact redesign additions
  "全部": "All",
  "筛选本页": "Filter Page",
  "显示 %d / %d 条": "Showing %d / %d",
  "物理安全底线": "Safety Floor",
  "急停监听": "E-Stop Key",
  "看门狗": "Watchdog",
  "急停": "E-Stop",
  "回环与监控": "Loopback & Monitor",
  "待启动监听": "Ready to Listen",
  "等待人工审批 (%d)": "Pending Approval (%d)",
  "AI 控车中 · %@": "AI Controlling · %@",
  "运行状态与结果": "Live Activity & Results",
  "权限配置": "Permissions",
  "详细安全护栏": "Safety Guardrails",
  "审计日志": "Audit Log",
  "CLI 安装与健康": "CLI & Health",
  "虚拟输入": "Virtual Input",
  "NT4 写入": "NT4 Writes",
  "暂无虚拟输入与 NT4 写入": "No virtual input or NT4 writes yet",
  "无已认证会话": "No sessions",
  "选择权限档位并应用后即可启动监听。": "Choose and apply a level to start listening.",
  "配置已就绪，点击「启动本机监听」接入 CLI。": "Policy ready; click Start Local Listener to accept CLI sessions.",
  "不可关闭；AI 无法修改策略或复位急停。": "Always enforced; AI cannot change policy or reset E-Stop.",
  "最长 %@ · 限幅 %d%% · 空闲 %@": "Max %@ · Clamp %d%% · Idle %@",
  "已关闭所有 AI 接口": "All AI interfaces closed",
  "仅只读 · 空闲 %@": "Read-Only · Idle %@",
  "第 %d 页 · %d 条": "Page %d · %d items",
  "尚未生成": "Not created",
  "读取失败": "Load failed",
  "会话 %d/4": "Sessions %d/4",
  "本地急停": "Local E-Stop",
  "远端急停": "Remote E-Stop",
  "监控不可用": "Monitor Unavailable",
  "驾驶模式": "Mode",
});

registerContextualTranslations("ai.audit.decision", {
  "放行": "Allowed",
  "拒绝": "Denied",
  "失败": "Failed",
  "事件": "Event",
});

registerContextualTranslations("ai.errorCode", {
  "未连接": "Not Connected",
});

registerContextualTranslations("ai.approval.action", {
  "拒绝": "Reject",
});

registerContextualTranslations("ai.target", {
  "未连接": "Disconnected",
});

// ============================================================================
// Presets, guardrails math & policy diffing (mirrors Sources/DSCore/AIPolicy.swift)
// ============================================================================

export function presetGuardrails(level: AIPermissionLevel): AIGuardrails {
  const base: AIGuardrails = {
    allowRealRobot: false,
    maxEnableDurationSeconds: 0,
    leaseIntervalSeconds: 1,
    maxStickMagnitude: 0,
    allowedModes: [],
    allowVirtualInput: false,
    allowNT4Write: false,
    nt4WritePrefixAllowlist: [],
    requirePerEnableApproval: true,
    allowRestartRobotCode: false,
    allowRebootRoboRIO: false,
    idleRevokeSeconds: 600,
  };
  switch (level) {
    case "off":
    case "readOnly":
      return base;
    case "simOnly":
      return {
        ...base,
        maxEnableDurationSeconds: 300,
        maxStickMagnitude: 1,
        allowedModes: ["teleop", "autonomous", "test"],
        allowVirtualInput: true,
        allowNT4Write: true,
      };
    case "askBeforeAct":
      return {
        ...base,
        maxEnableDurationSeconds: 5,
        maxStickMagnitude: 0.25,
        allowedModes: ["teleop"],
      };
    case "benchTuning":
      return {
        ...base,
        maxEnableDurationSeconds: 5,
        maxStickMagnitude: 0.25,
        allowedModes: ["teleop", "test"],
        allowVirtualInput: true,
        allowNT4Write: true,
        nt4WritePrefixAllowlist: ["/SmartDashboard/", "/Tuning/"],
      };
    case "fullAccess":
      return {
        ...base,
        maxEnableDurationSeconds: 300,
        maxStickMagnitude: 1,
        allowedModes: ["teleop", "autonomous", "test", "practice"],
        allowVirtualInput: true,
        allowNT4Write: true,
      };
  }
}

export function utf8ByteLength(text: string): number {
  let bytes = 0;
  for (const ch of text) {
    const cp = ch.codePointAt(0) ?? 0;
    if (cp <= 0x7f) bytes += 1;
    else if (cp <= 0x7ff) bytes += 2;
    else if (cp <= 0xffff) bytes += 3;
    else bytes += 4;
  }
  return bytes;
}

export function normalizePrefixes(prefixes: string[]): string[] {
  const seen = new Set<string>();
  const kept: string[] = [];
  for (const raw of prefixes) {
    const trimmed = raw.trim();
    if (!trimmed) continue;
    if (utf8ByteLength(trimmed) > AI_GUARDRAIL_LIMITS.maxWritePrefixBytes) continue;
    if (seen.has(trimmed)) continue;
    seen.add(trimmed);
    kept.push(trimmed);
    if (kept.length >= AI_GUARDRAIL_LIMITS.maxWritePrefixes) break;
  }
  return kept.sort();
}

export function normalizeModes(modes: AIRobotMode[]): AIRobotMode[] {
  const set = new Set(modes);
  return AI_MODES.filter((mode) => set.has(mode));
}

export function guardrailsEqual(a: AIGuardrails, b: AIGuardrails): boolean {
  const modesA = normalizeModes(a.allowedModes);
  const modesB = normalizeModes(b.allowedModes);
  const prefA = normalizePrefixes(a.nt4WritePrefixAllowlist);
  const prefB = normalizePrefixes(b.nt4WritePrefixAllowlist);
  return (
    a.allowRealRobot === b.allowRealRobot &&
    a.maxEnableDurationSeconds === b.maxEnableDurationSeconds &&
    a.leaseIntervalSeconds === b.leaseIntervalSeconds &&
    a.maxStickMagnitude === b.maxStickMagnitude &&
    a.allowVirtualInput === b.allowVirtualInput &&
    a.allowNT4Write === b.allowNT4Write &&
    a.requirePerEnableApproval === b.requirePerEnableApproval &&
    a.allowRestartRobotCode === b.allowRestartRobotCode &&
    a.allowRebootRoboRIO === b.allowRebootRoboRIO &&
    a.idleRevokeSeconds === b.idleRevokeSeconds &&
    modesA.length === modesB.length &&
    modesA.every((m, idx) => m === modesB[idx]) &&
    prefA.length === prefB.length &&
    prefA.every((p, idx) => p === prefB[idx])
  );
}

export interface AIPolicyDraft {
  level: AIPermissionLevel;
  guardrails: AIGuardrails;
}

export function validatePolicyDraft(draft: AIPolicyDraft): string[] {
  const errors: string[] = [];
  const g = draft.guardrails;
  if (!Number.isFinite(g.maxEnableDurationSeconds) || g.maxEnableDurationSeconds < AI_GUARDRAIL_LIMITS.maxEnableDurationMin || g.maxEnableDurationSeconds > AI_GUARDRAIL_LIMITS.maxEnableDurationMax) {
    errors.push(t("单次使能时长上限必须在 0 到 3600 秒之间。"));
  }
  if (!Number.isFinite(g.leaseIntervalSeconds) || g.leaseIntervalSeconds < AI_GUARDRAIL_LIMITS.leaseIntervalMin || g.leaseIntervalSeconds > AI_GUARDRAIL_LIMITS.leaseIntervalMax) {
    errors.push(t("心跳续约周期必须在 0.05 到 60 秒之间。"));
  }
  if (!Number.isFinite(g.maxStickMagnitude) || g.maxStickMagnitude < AI_GUARDRAIL_LIMITS.maxStickMagnitudeMin || g.maxStickMagnitude > AI_GUARDRAIL_LIMITS.maxStickMagnitudeMax) {
    errors.push(t("虚拟摇杆限幅必须在 0% 到 100% 之间。"));
  }
  if (!Number.isFinite(g.idleRevokeSeconds) || g.idleRevokeSeconds < AI_GUARDRAIL_LIMITS.idleRevokeMin || g.idleRevokeSeconds > AI_GUARDRAIL_LIMITS.idleRevokeMax) {
    errors.push(t("空闲自动撤权时长必须在 1 到 86400 秒之间。"));
  }
  if (g.nt4WritePrefixAllowlist.length > AI_GUARDRAIL_LIMITS.maxWritePrefixes) {
    errors.push(t("NT4 前缀白名单最多 64 条。"));
  }
  if (g.nt4WritePrefixAllowlist.some((p) => !p.trim() || utf8ByteLength(p.trim()) > AI_GUARDRAIL_LIMITS.maxWritePrefixBytes)) {
    errors.push(t("单条 NT4 前缀不能为空且不能超过 128 字节。"));
  }
  return errors;
}

/**
 * Builds the exact payload for `ai_policy_update`.
 * Never includes read-only summary fields (`levelSummary`, `allows`) or `null` entries,
 * and always enforces Phase 3 real-robot / restart flags as false.
 */
export function buildPolicyInput(draft: AIPolicyDraft): AIPolicyInput {
  if (draft.level === "off") {
    return { level: "off" };
  }
  const cleanGuardrails: AIGuardrails = {
    allowRealRobot: false,
    maxEnableDurationSeconds: draft.guardrails.maxEnableDurationSeconds,
    leaseIntervalSeconds: draft.guardrails.leaseIntervalSeconds,
    maxStickMagnitude: draft.guardrails.maxStickMagnitude,
    allowedModes: normalizeModes(draft.guardrails.allowedModes.filter((m) => m !== "practice")),
    allowVirtualInput: Boolean(draft.guardrails.allowVirtualInput),
    allowNT4Write: Boolean(draft.guardrails.allowNT4Write),
    nt4WritePrefixAllowlist: normalizePrefixes(draft.guardrails.nt4WritePrefixAllowlist),
    requirePerEnableApproval: Boolean(draft.guardrails.requirePerEnableApproval),
    allowRestartRobotCode: false,
    allowRebootRoboRIO: false,
    idleRevokeSeconds: draft.guardrails.idleRevokeSeconds,
  };
  if (draft.level === "readOnly" && guardrailsEqual(cleanGuardrails, presetGuardrails("readOnly"))) {
    return { level: "readOnly" };
  }
  return { level: draft.level, guardrails: cleanGuardrails };
}

function levelRank(level: AIPermissionLevel): number {
  const idx = AI_LEVELS.indexOf(level);
  return idx === -1 ? 0 : idx;
}

export interface PolicyChangeSummary {
  changed: boolean;
  isRelaxation: boolean;
  isTightening: boolean;
  isStandardRevoke: boolean;
}

/** Mirrors AIPolicy.compare + AIDesktopControl.update relaxation/tightening classification. */
export function classifyPolicyChange(
  current: AIPolicyState,
  draft: AIPolicyDraft,
  effectiveLevel?: AIPermissionLevel,
): PolicyChangeSummary {
  const effective = effectiveLevel ?? current.level;
  const oldG = current.guardrails;
  const newG = draft.guardrails;
  const restores = levelRank(draft.level) > levelRank(effective);
  const sameConfig = current.level === draft.level && guardrailsEqual(oldG, newG);
  if (sameConfig && !restores) {
    return { changed: false, isRelaxation: false, isTightening: false, isStandardRevoke: false };
  }
  const isStandardRevoke =
    draft.level === "off" ||
    (levelRank(current.level) > levelRank("readOnly") &&
      draft.level === "readOnly" &&
      guardrailsEqual(newG, presetGuardrails("readOnly")));

  let relaxed = false;
  let tightened = false;

  if (levelRank(draft.level) > levelRank(current.level)) relaxed = true;
  if (levelRank(draft.level) < levelRank(current.level)) tightened = true;
  if (current.level === "askBeforeAct" && draft.level === "simOnly") relaxed = true;
  if (current.level === "simOnly" && draft.level === "askBeforeAct") tightened = true;

  if (!isStandardRevoke) {
    if (!oldG.allowRealRobot && newG.allowRealRobot) relaxed = true;
    if (oldG.allowRealRobot && !newG.allowRealRobot) tightened = true;
    if (newG.maxEnableDurationSeconds > oldG.maxEnableDurationSeconds) relaxed = true;
    if (newG.maxEnableDurationSeconds < oldG.maxEnableDurationSeconds) tightened = true;
    if (newG.leaseIntervalSeconds > oldG.leaseIntervalSeconds) relaxed = true;
    if (newG.leaseIntervalSeconds < oldG.leaseIntervalSeconds) tightened = true;
    if (newG.maxStickMagnitude > oldG.maxStickMagnitude) relaxed = true;
    if (newG.maxStickMagnitude < oldG.maxStickMagnitude) tightened = true;
    if (!oldG.allowVirtualInput && newG.allowVirtualInput) relaxed = true;
    if (oldG.allowVirtualInput && !newG.allowVirtualInput) tightened = true;
    if (!oldG.allowNT4Write && newG.allowNT4Write) relaxed = true;
    if (oldG.allowNT4Write && !newG.allowNT4Write) tightened = true;
    if (oldG.requirePerEnableApproval && !newG.requirePerEnableApproval) relaxed = true;
    if (!oldG.requirePerEnableApproval && newG.requirePerEnableApproval) tightened = true;
    if (!oldG.allowRestartRobotCode && newG.allowRestartRobotCode) relaxed = true;
    if (oldG.allowRestartRobotCode && !newG.allowRestartRobotCode) tightened = true;
    if (!oldG.allowRebootRoboRIO && newG.allowRebootRoboRIO) relaxed = true;
    if (oldG.allowRebootRoboRIO && !newG.allowRebootRoboRIO) tightened = true;
    if (newG.idleRevokeSeconds > oldG.idleRevokeSeconds) relaxed = true;
    if (newG.idleRevokeSeconds < oldG.idleRevokeSeconds) tightened = true;

    const oldModes = new Set(oldG.allowedModes);
    const newModes = new Set(newG.allowedModes);
    if ([...newModes].some((m) => !oldModes.has(m))) relaxed = true;
    if ([...oldModes].some((m) => !newModes.has(m))) tightened = true;

    const oldPref = normalizePrefixes(oldG.nt4WritePrefixAllowlist);
    const newPref = normalizePrefixes(newG.nt4WritePrefixAllowlist);
    if (oldPref.length === 0) {
      if (newPref.length > 0) tightened = true;
    } else if (newPref.length === 0) {
      relaxed = true;
    } else {
      const oldSet = new Set(oldPref);
      const newSet = new Set(newPref);
      if (newPref.some((p) => !oldSet.has(p))) relaxed = true;
      if (oldPref.some((p) => !newSet.has(p))) tightened = true;
    }
  }

  const isRelaxation = restores || (!isStandardRevoke && relaxed);
  const isTightening = isStandardRevoke || tightened;
  return { changed: true, isRelaxation, isTightening, isStandardRevoke };
}

// ============================================================================
// Untrusted text & value sanitization (defense-in-depth over AIUntrustedData)
// ============================================================================

function needsControlEscape(cp: number): boolean {
  if (cp <= 0x08 || cp === 0x0b || cp === 0x0c || (cp >= 0x0e && cp <= 0x1f)) return true;
  if (cp >= 0x7f && cp <= 0x9f) return true;
  if (cp >= 0x200b && cp <= 0x200f) return true;
  if (cp >= 0x202a && cp <= 0x202e) return true;
  if (cp >= 0x2060 && cp <= 0x2064) return true;
  if (cp >= 0x2066 && cp <= 0x2069) return true;
  if (cp === 0xfeff || (cp >= 0xfff9 && cp <= 0xfffb)) return true;
  if (cp >= 0xe0000 && cp <= 0xe007f) return true;
  return false;
}

function escapeCodePoint(cp: number): string {
  if (cp <= 0xffff) return `\\u${cp.toString(16).toUpperCase().padStart(4, "0")}`;
  return `\\u{${cp.toString(16).toUpperCase()}}`;
}

/** Escapes invisible/BiDi/control code points and bounds display length. Never produces HTML. */
export function escapeUntrustedText(raw: string, maxChars = 4096): { text: string; truncated: boolean } {
  const normalized = raw.replace(/\r\n/g, "\n");
  let out = "";
  let count = 0;
  let truncated = false;
  for (const ch of normalized) {
    const cp = ch.codePointAt(0) ?? 0;
    const piece = cp === 0x0d ? "\\u000D" : needsControlEscape(cp) ? escapeCodePoint(cp) : ch;
    if (count + piece.length > maxChars) {
      truncated = true;
      break;
    }
    out += piece;
    count += piece.length;
  }
  return { text: out, truncated };
}

export interface DisplayUntrusted {
  text: string;
  truncated: boolean;
  originalByteCount: number;
  source?: string;
}

export function formatUntrustedEnvelope(input: AIUntrustedText | string | null | undefined, maxChars = 256): DisplayUntrusted {
  if (input == null) return { text: "", truncated: false, originalByteCount: 0 };
  if (typeof input === "string") {
    const safe = escapeUntrustedText(input, maxChars);
    return { text: safe.text, truncated: safe.truncated, originalByteCount: utf8ByteLength(input) };
  }
  const safe = escapeUntrustedText(input.text ?? "", maxChars);
  return {
    text: safe.text,
    truncated: Boolean(input.truncated) || safe.truncated,
    originalByteCount: Math.max(input.originalByteCount ?? 0, utf8ByteLength(input.text ?? "")),
    source: input.source,
  };
}

export function formatUntrustedJSON(value: unknown, maxChars = 1500): { text: string; truncated: boolean } {
  let raw: string;
  try {
    raw = JSON.stringify(value, null, 2) ?? "null";
  } catch {
    raw = "[unserializable]";
  }
  return escapeUntrustedText(raw, maxChars);
}

/** Escapes invisible/BiDi/control code points without truncating any content. */
export function escapeUntrustedTextFull(raw: string): string {
  const normalized = raw.replace(/\r\n/g, "\n");
  let out = "";
  for (const ch of normalized) {
    const cp = ch.codePointAt(0) ?? 0;
    out += cp === 0x0d ? "\\u000D" : needsControlEscape(cp) ? escapeCodePoint(cp) : ch;
  }
  return out;
}

const MAX_SAFE_INT_BIGINT = 9007199254740991n;

export type RawJSONPrettyResult =
  | {
      ok: true;
      text: string;
      hasLargeInt: boolean;
      rootType: "object" | "array" | "primitive";
      topObjectFields?: Record<string, { raw: string; stringValue?: string }>;
    }
  | { ok: false; reason: string };

/**
 * Lossless lexical JSON validator and pretty-printer that NEVER converts numeric tokens
 * through JS Number, preserving 64-bit integers (> 2^53 - 1) and arbitrary decimal literals verbatim.
 */
export function prettyPrintRawJSON(raw: string, maxDepth = 64): RawJSONPrettyResult {
  let pos = 0;
  const len = raw.length;
  let hasLargeInt = false;

  const skipWs = () => {
    while (pos < len) {
      const c = raw.charCodeAt(pos);
      if (c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0d) pos += 1;
      else break;
    }
  };

  const parseStringToken = (): { rawToken: string; decoded: string } | null => {
    if (pos >= len || raw.charCodeAt(pos) !== 0x22) return null;
    const start = pos;
    pos += 1;
    let decoded = "";
    while (pos < len) {
      const c = raw.charCodeAt(pos);
      if (c === 0x22) {
        pos += 1;
        return { rawToken: raw.slice(start, pos), decoded };
      }
      if (c < 0x20) return null;
      if (c === 0x5c) {
        pos += 1;
        if (pos >= len) return null;
        const esc = raw[pos];
        if (esc === '"' || esc === "\\" || esc === "/") {
          decoded += esc;
          pos += 1;
        } else if (esc === "b") {
          decoded += "\b";
          pos += 1;
        } else if (esc === "f") {
          decoded += "\f";
          pos += 1;
        } else if (esc === "n") {
          decoded += "\n";
          pos += 1;
        } else if (esc === "r") {
          decoded += "\r";
          pos += 1;
        } else if (esc === "t") {
          decoded += "\t";
          pos += 1;
        } else if (esc === "u") {
          const hex = raw.slice(pos + 1, pos + 5);
          if (!/^[0-9a-fA-F]{4}$/.test(hex)) return null;
          decoded += String.fromCharCode(parseInt(hex, 16));
          pos += 5;
        } else {
          return null;
        }
      } else {
        decoded += raw[pos];
        pos += 1;
      }
    }
    return null;
  };

  const parseNumberToken = (): string | null => {
    const start = pos;
    if (pos < len && raw[pos] === "-") pos += 1;
    if (pos >= len) return null;
    if (raw[pos] === "0") {
      pos += 1;
    } else if (raw[pos] >= "1" && raw[pos] <= "9") {
      while (pos < len && raw[pos] >= "0" && raw[pos] <= "9") pos += 1;
    } else {
      return null;
    }
    let isInt = true;
    if (pos < len && raw[pos] === ".") {
      isInt = false;
      pos += 1;
      const fracStart = pos;
      while (pos < len && raw[pos] >= "0" && raw[pos] <= "9") pos += 1;
      if (pos === fracStart) return null;
    }
    if (pos < len && (raw[pos] === "e" || raw[pos] === "E")) {
      isInt = false;
      pos += 1;
      if (pos < len && (raw[pos] === "+" || raw[pos] === "-")) pos += 1;
      const expStart = pos;
      while (pos < len && raw[pos] >= "0" && raw[pos] <= "9") pos += 1;
      if (pos === expStart) return null;
    }
    const token = raw.slice(start, pos);
    if (token.length > 80) return null;
    if (isInt) {
      try {
        const bi = BigInt(token);
        if (bi > MAX_SAFE_INT_BIGINT || bi < -MAX_SAFE_INT_BIGINT) {
          hasLargeInt = true;
        }
      } catch {
        return null;
      }
    }
    return token;
  };

  const formatValue = (depth: number, collectTopObject: boolean): { text: string; kind: "object" | "array" | "primitive"; topFields?: Record<string, { raw: string; stringValue?: string }> } | null => {
    if (depth > maxDepth) return null;
    skipWs();
    if (pos >= len) return null;
    const ch = raw[pos];
    const indent = "  ".repeat(depth);
    const parentIndent = "  ".repeat(depth - 1);

    if (ch === "{") {
      pos += 1;
      skipWs();
      const topFields: Record<string, { raw: string; stringValue?: string }> | undefined = collectTopObject ? {} : undefined;
      if (pos < len && raw[pos] === "}") {
        pos += 1;
        return { text: "{}", kind: "object", topFields };
      }
      const parts: string[] = [];
      const seenKeys = new Set<string>();
      while (true) {
        skipWs();
        const keyTok = parseStringToken();
        if (!keyTok || seenKeys.has(keyTok.decoded)) return null;
        seenKeys.add(keyTok.decoded);
        skipWs();
        if (pos >= len || raw[pos] !== ":") return null;
        pos += 1;
        skipWs();
        const valStart = pos;
        let valStringDecoded: string | undefined;
        if (collectTopObject && pos < len && raw[pos] === '"') {
          const saved = pos;
          const strProbe = parseStringToken();
          pos = saved;
          if (strProbe) valStringDecoded = strProbe.decoded;
        }
        const valRes = formatValue(depth + 1, false);
        if (!valRes) return null;
        const valRaw = raw.slice(valStart, pos).trim();
        if (topFields) {
          topFields[keyTok.decoded] = { raw: valRaw, stringValue: valStringDecoded };
        }
        parts.push(`${indent}${escapeUntrustedTextFull(keyTok.rawToken)}: ${valRes.text}`);
        skipWs();
        if (pos >= len) return null;
        if (raw[pos] === ",") {
          pos += 1;
          continue;
        }
        if (raw[pos] === "}") {
          pos += 1;
          return { text: `{\n${parts.join(",\n")}\n${parentIndent}}`, kind: "object", topFields };
        }
        return null;
      }
    }

    if (ch === "[") {
      pos += 1;
      skipWs();
      if (pos < len && raw[pos] === "]") {
        pos += 1;
        return { text: "[]", kind: "array" };
      }
      const parts: string[] = [];
      while (true) {
        skipWs();
        const valRes = formatValue(depth + 1, false);
        if (!valRes) return null;
        parts.push(`${indent}${valRes.text}`);
        skipWs();
        if (pos >= len) return null;
        if (raw[pos] === ",") {
          pos += 1;
          continue;
        }
        if (raw[pos] === "]") {
          pos += 1;
          return { text: `[\n${parts.join(",\n")}\n${parentIndent}]`, kind: "array" };
        }
        return null;
      }
    }

    if (ch === '"') {
      const tok = parseStringToken();
      if (!tok) return null;
      return { text: escapeUntrustedTextFull(tok.rawToken), kind: "primitive" };
    }

    if (ch === "-" || (ch >= "0" && ch <= "9")) {
      const num = parseNumberToken();
      if (!num) return null;
      return { text: num, kind: "primitive" };
    }

    if (raw.startsWith("true", pos)) {
      pos += 4;
      return { text: "true", kind: "primitive" };
    }
    if (raw.startsWith("false", pos)) {
      pos += 5;
      return { text: "false", kind: "primitive" };
    }
    if (raw.startsWith("null", pos)) {
      pos += 4;
      return { text: "null", kind: "primitive" };
    }
    return null;
  };

  const res = formatValue(1, true);
  if (!res) return { ok: false, reason: "invalid_raw_json" };
  skipWs();
  if (pos !== len) return { ok: false, reason: "invalid_raw_json" };
  return {
    ok: true,
    text: res.text,
    hasLargeInt,
    rootType: res.kind,
    topObjectFields: res.topFields,
  };
}

export type AIApprovalIntegrityReason =
  | "missing_raw_binding"
  | "invalid_raw_json"
  | "payload_too_large"
  | "binding_mismatch";

export interface AIApprovalParamsView {
  verifiable: boolean;
  unverifiableReason?: AIApprovalIntegrityReason;
  formattedParams: string;
  formattedRequest: string | null;
  rawParamsText: string;
  rawRequestText: string | null;
  byteLength: number;
  charLength: number;
  hasLargeInt: boolean;
  isLong: boolean;
}

export function approvalIntegrityMessage(reason: AIApprovalIntegrityReason): string {
  switch (reason) {
    case "missing_raw_binding":
      return t("宿主未提供原始绑定参数（rawParamsJson），无法排除截断或大整数精度丢失风险；请拒绝或紧急切断。");
    case "invalid_raw_json":
      return t("原始绑定参数 JSON 格式无效或嵌套过深，无法安全核对；已禁止批准，请拒绝或紧急切断。");
    case "payload_too_large":
      return format("原始参数超出前端安全核对上限（%d B），为防卡顿与截断已禁止批准；请拒绝或紧急切断。", AI_APPROVAL_MAX_RAW_BYTES);
    case "binding_mismatch":
      return t("展示字段与后端原始绑定请求不一致，已禁止批准；请拒绝或紧急切断。");
  }
}

export function inspectApprovalParams(item: AIPendingApproval): AIApprovalParamsView {
  const rawParams = typeof item.rawParamsJson === "string" && item.rawParamsJson.length > 0 ? item.rawParamsJson : null;
  const rawRequest = typeof item.rawRequestJson === "string" && item.rawRequestJson.length > 0 ? item.rawRequestJson : null;

  if (!rawParams) {
    const fallback = formatUntrustedJSON(item.request.params, 1500);
    return {
      verifiable: false,
      unverifiableReason: "missing_raw_binding",
      formattedParams: fallback.text + (fallback.truncated ? "\n…" : ""),
      formattedRequest: null,
      rawParamsText: fallback.text,
      rawRequestText: null,
      byteLength: utf8ByteLength(fallback.text),
      charLength: fallback.text.length,
      hasLargeInt: false,
      isLong: false,
    };
  }

  const byteLength = utf8ByteLength(rawParams);
  if (byteLength > AI_APPROVAL_MAX_RAW_BYTES || (rawRequest && utf8ByteLength(rawRequest) > AI_APPROVAL_MAX_RAW_BYTES)) {
    const preview = escapeUntrustedText(rawParams, 512).text;
    return {
      verifiable: false,
      unverifiableReason: "payload_too_large",
      formattedParams: `${preview}\n…`,
      formattedRequest: null,
      rawParamsText: rawParams,
      rawRequestText: rawRequest,
      byteLength,
      charLength: rawParams.length,
      hasLargeInt: false,
      isLong: true,
    };
  }

  const parsedParams = prettyPrintRawJSON(rawParams);
  if (!parsedParams.ok || parsedParams.rootType !== "object") {
    return {
      verifiable: false,
      unverifiableReason: "invalid_raw_json",
      formattedParams: escapeUntrustedText(rawParams, 512).text,
      formattedRequest: null,
      rawParamsText: rawParams,
      rawRequestText: rawRequest,
      byteLength,
      charLength: rawParams.length,
      hasLargeInt: false,
      isLong: false,
    };
  }

  let formattedRequest: string | null = null;
  let hasLargeInt = parsedParams.hasLargeInt;

  if (rawRequest) {
    const parsedReq = prettyPrintRawJSON(rawRequest);
    if (!parsedReq.ok || parsedReq.rootType !== "object" || !parsedReq.topObjectFields) {
      return {
        verifiable: false,
        unverifiableReason: "invalid_raw_json",
        formattedParams: parsedParams.text,
        formattedRequest: null,
        rawParamsText: rawParams,
        rawRequestText: rawRequest,
        byteLength,
        charLength: rawParams.length,
        hasLargeInt,
        isLong: false,
      };
    }
    const fields = parsedReq.topObjectFields;
    const methodOk = fields.method?.stringValue === item.request.method;
    const sessionOk = fields.session?.stringValue === item.request.session;
    const targetOk = fields.target?.stringValue === item.request.target;
    const paramsFieldRaw = fields.params?.raw;
    const paramsFieldPretty = paramsFieldRaw ? prettyPrintRawJSON(paramsFieldRaw) : null;
    const paramsMatch = Boolean(paramsFieldPretty?.ok && paramsFieldPretty.text === parsedParams.text);

    if (!methodOk || !sessionOk || !targetOk || !paramsMatch) {
      return {
        verifiable: false,
        unverifiableReason: "binding_mismatch",
        formattedParams: parsedParams.text,
        formattedRequest: parsedReq.text,
        rawParamsText: rawParams,
        rawRequestText: rawRequest,
        byteLength,
        charLength: rawParams.length,
        hasLargeInt: hasLargeInt || parsedReq.hasLargeInt,
        isLong: parsedParams.text.length > 600,
      };
    }
    formattedRequest = parsedReq.text;
    hasLargeInt = hasLargeInt || parsedReq.hasLargeInt;
  }

  const lineCount = parsedParams.text.split("\n").length;
  return {
    verifiable: true,
    formattedParams: parsedParams.text,
    formattedRequest,
    rawParamsText: rawParams,
    rawRequestText: rawRequest,
    byteLength,
    charLength: rawParams.length,
    hasLargeInt,
    isLong: parsedParams.text.length > 600 || lineCount > 14,
  };
}

/** Formats NT4 before/after JSON (scalar, array, raw, untrusted string, bounded preview, or null). */
export function formatNT4Value(value: unknown): { text: string; untrusted: boolean; truncated: boolean } {
  if (value === null || value === undefined) {
    return { text: t("未知"), untrusted: false, truncated: false };
  }
  if (typeof value !== "object") {
    const safe = escapeUntrustedText(String(value), 256);
    return { text: safe.text, untrusted: true, truncated: safe.truncated };
  }
  const obj = value as Record<string, unknown>;
  if (obj.truncated === true && typeof obj.preview === "string") {
    const safe = escapeUntrustedText(obj.preview, 240);
    const bytes = typeof obj.originalBytes === "number" ? obj.originalBytes : 0;
    return { text: `${safe.text} [${format("已截断 · 原始 %d B", bytes)}]`, untrusted: true, truncated: true };
  }
  if (typeof obj.type === "string") {
    const kind = obj.type;
    if (kind === "raw") {
      const byteCount = typeof obj.byteCount === "number" ? obj.byteCount : 0;
      const trunc = obj.truncated === true;
      return { text: `raw (${byteCount} B${trunc ? ", …" : ""})`, untrusted: true, truncated: trunc };
    }
    if (kind === "string") {
      const inner = obj.value as AIUntrustedText | string | undefined;
      const formatted = formatUntrustedEnvelope(inner, 240);
      return { text: `string: "${formatted.text}"`, untrusted: true, truncated: formatted.truncated };
    }
    if (kind === "string[]" && Array.isArray(obj.value)) {
      let anyTrunc = false;
      const items = obj.value.slice(0, 8).map((item) => {
        const f = formatUntrustedEnvelope(item as AIUntrustedText | string, 80);
        if (f.truncated) anyTrunc = true;
        return `"${f.text}"`;
      });
      if (obj.value.length > 8) {
        items.push(`+${obj.value.length - 8}`);
        anyTrunc = true;
      }
      return { text: `string[${obj.value.length}]: [${items.join(", ")}]`, untrusted: true, truncated: anyTrunc };
    }
    if (Array.isArray(obj.value)) {
      const preview = obj.value.slice(0, 8).map((v) => String(v)).join(", ");
      const suffix = obj.value.length > 8 ? `, +${obj.value.length - 8}` : "";
      return { text: `${kind}[${obj.value.length}]: [${preview}${suffix}]`, untrusted: false, truncated: obj.value.length > 8 };
    }
    const safeVal = escapeUntrustedText(String(obj.value), 200);
    return { text: `${kind}: ${safeVal.text}`, untrusted: false, truncated: safeVal.truncated };
  }
  const fallback = formatUntrustedJSON(value, 240);
  return { text: fallback.text, untrusted: true, truncated: fallback.truncated };
}

// ============================================================================
// Localization helpers
// ============================================================================

export function levelLabel(level: AIPermissionLevel): string {
  switch (level) {
    case "off": return t("关闭");
    case "readOnly": return t("只读");
    case "simOnly": return t("仅仿真");
    case "askBeforeAct": return t("逐次审批");
    case "benchTuning": return t("台架调参");
    case "fullAccess": return t("完全访问");
  }
}

export function levelDescription(level: AIPermissionLevel): string {
  switch (level) {
    case "off": return t("关闭本机 AI 接口，拒绝一切 CLI 接入与监听。");
    case "readOnly": return t("可读取状态、控制台、日志与 NT4；不允许任何控制或写入。");
    case "simOnly": return t("仅允许控制显式配置的本机回环仿真器（127.0.0.1），严禁真机。");
    case "askBeforeAct": return t("本阶段仅限仿真；每次切模式、使能、虚拟输入和 NT4 写入均需人工确认。");
    case "benchTuning": return t("面向真机架空调参的短租约限幅档位；本阶段未开放真机 AI 控制。");
    case "fullAccess": return t("面向真机落地的全模式高权限档位；本阶段未开放真机 AI 控制。");
  }
}

export function modeLabel(mode: AIRobotMode): string {
  switch (mode) {
    case "teleop": return t("遥控（Teleop）");
    case "autonomous": return t("自动（Autonomous）");
    case "test": return t("测试（Test）");
    case "practice": return t("练习赛（Practice）");
  }
}

export function niModeLabel(raw: number): string {
  if (raw === 1) return t("测试");
  if (raw === 2) return t("自动");
  return t("遥控");
}

export function errorCodeLabel(code: string): string {
  switch (code) {
    case "DENIED_BY_POLICY": return t("策略拒绝");
    case "REJECTED_BY_APPROVAL": return t("审批未通过");
    case "BLOCKED_BY_SAFETY_GATE": return t("安全门拦截");
    case "EXCEEDED_LIMIT": return t("超出限制");
    case "ABORTED_BY_HUMAN": return t("人工中止");
    case "ABORTED_BY_STOP_REQUEST": return t("停机请求中止");
    case "TIMEOUT_AUTO_DISABLED": return t("超时自动失能");
    case "RATE_LIMITED": return t("触发限流熔断");
    case "INVALID_ARGUMENT": return t("参数无效");
    case "PROTOCOL_MISMATCH": return t("协议不匹配");
    case "UNAUTHORIZED": return t("未授权");
    case "NOT_CONNECTED": return t("未连接", "ai.errorCode");
    case "NOT_FOUND": return t("未找到");
    case "UNAVAILABLE": return t("服务不可用");
    case "TIMEOUT": return t("操作超时");
    case "CORRUPT_FILE": return t("文件损坏");
    case "IO_ERROR": return t("文件读写失败");
    case "METHOD_NOT_FOUND": return t("方法不存在");
    case "INTERNAL_ERROR": return t("内部错误");
    case "IPC_ERROR": return t("通信异常");
    case "NETWORK_ERROR": return t("网络异常");
    case "INVALID_RESPONSE": return t("响应格式异常");
    case "CONFLICT": return t("状态冲突");
    default: return code;
  }
}

export function errorReasonMessage(reason: string | undefined, code?: string): string {
  switch (reason) {
    case "desktop_window_required":
      return t("仅受信任的本地打包主窗口可执行 AI 管理操作（开发服务器或外部页面已被后端安全拦截）。");
    case "desktop_unavailable":
      return t("桌面 AI 宿主当前不可用或审计/监听尚未初始化。");
    case "policy_relaxation_requires_disabled":
      return t("当前存在使能、实体手柄输入、活跃租约、待审批或联机占用，放宽权限或恢复控制必须在完全失能空闲时进行。");
    case "simulation_only":
      return t("本阶段仅开放仿真权限，拒绝台架调参、完全访问、真机控制与重启类授权。");
    case "desktop_safety_unavailable":
      return t("全局停机监听、生命周期监视、看门狗或急停门禁未全部就绪，无法开放或恢复控制权限。");
    case "approval_blocked":
      return t("当前处于暂停、实体介入、安全门未就绪或非控制档位，无法批准该操作。");
    case "approval_invalid_or_expired":
      return t("审批条目不存在、已过期或已被撤销。");
    case "approval_queue_full":
      return t("审批队列已满（最多 16 条）。");
    case "cli_binary_missing_or_untrusted":
      return t("未找到可信的随包 CLI 二进制文件，无法执行安装。");
    case "unsafe_cli_path":
      return t("受保护 CLI 路径检查未通过：~/.local/bin 目录权限不安全、存在同名普通文件或指向其他位置的旧符号链接；宿主不会覆盖原文件。");
    case "resume_unavailable":
      return t("当前无法恢复（策略已关闭或实体手柄仍处于输入状态）。");
    case "invalid_host_arguments":
    case "invalid_control_arguments":
      return t("宿主收到无效参数或包含未允许字段。");
    case "invalid_page":
      return t("分页参数无效（limit 须为 1–100，before 须为正整数）。");
    case "non_loopback_target":
      return t("目标不是显式配置的 127.0.0.1 本机回环对端。");
    case "robot_code_missing":
      return t("机器人程序未就绪。");
    case "control_occupied":
      return t("当前控制权被其他操作占用。");
    case "lifecycle_unavailable":
      return t("系统生命周期监视不可用。");
    case "malformed_host_response":
      return t("未收到合法的宿主响应数据，已按安全失败处理。");
    case "invoke_rejected":
      return t("与桌面后端的 IPC 调用失败。");
    case "network_error":
    case "transport_disconnected":
      return t("与桌面宿主的连接中断或发生网络错误。");
    case "stop_in_progress":
      return t("正在执行暂停或紧急切断，已阻止冲突的控制操作。");
    case "action_in_progress":
      return t("已有控制操作正在提交，请等待当前请求完成。");
    case "timeout":
      return t("等待桌面宿主响应超时，状态尚未确认。");
    case "superseded_by_stop":
      return t("该操作已被更新的停机请求取代。");
    case "audit_export_page_mismatch":
      return t("导出的审计日志记录与当前屏幕展示的记录不一致（日志可能已轮转或发生变化），已取消导出；请先刷新日志后重试。");
    default:
      if (reason) {
        const stopLabel = stopReasonLabel(reason, false);
        if (stopLabel) return stopLabel;
        return `${errorCodeLabel(code ?? "")} (${escapeUntrustedText(reason, 96).text})`;
      }
      return errorCodeLabel(code ?? "UNAVAILABLE");
  }
}

export function stopReasonLabel(reason: string | null | undefined, fallbackRaw = true): string {
  if (!reason) return "";
  switch (reason) {
    case "pause": return t("人工暂停");
    case "cutoff": return t("紧急切断停机");
    case "policy_tightened": return t("策略收紧自动停机");
    case "human_intervention": return t("人工介入（暂停或实体手柄）");
    case "operator_disabled": return t("操作员失能");
    case "lease_expired": return t("租约超时自动失能");
    case "idle_revoked": return t("空闲自动撤权停机");
    case "breaker_tripped": return t("熔断触发停机");
    case "session_closed": return t("会话断开自动停机");
    case "audit_failed": return t("审计写入失败紧急切断");
    case "approval_connection_closed": return t("审批等待期间连接断开");
    case "disabled_by_owner": return t("持有者主动失能");
    case "disabled_by_stop_request": return t("其他会话停机请求");
    case "non_loopback_target": return t("目标不是显式配置的 127.0.0.1 本机回环对端。");
    case "robot_code_missing": return t("机器人程序未就绪。");
    case "control_occupied": return t("当前控制权被其他操作占用。");
    case "lifecycle_unavailable": return t("系统生命周期监视不可用。");
    case "robot_connection_lost":
    case "notConnected":
      return t("机器人通信断开");
    case "remoteEstop":
    case "robot_reports_estop":
      return t("远端急停上报");
    case "estopLatched":
      return t("本地急停锁存");
    case "watchdogUnhealthy":
      return t("界面心跳异常");
    case "globalStopUnavailable":
      return t("全局急停监听未就绪");
    case "lifecycle_disable":
      return t("系统生命周期事件失能");
    default:
      return fallbackRaw ? escapeUntrustedText(reason, 96).text : "";
  }
}

export function cliPathIssueMessage(issue: string): string {
  switch (issue) {
    case "occupied_by_file":
      return t("~/.local/bin/msds-ai-cli 已被普通文件占用，宿主不会覆盖非托管文件；请先手动核查并移走该文件，再安装 CLI 链接。");
    case "stale_or_foreign_symlink":
      return t("~/.local/bin/msds-ai-cli 指向其他程序或旧版路径，宿主不会覆盖或卸载外部符号链接；请手动移除后再重新安装。");
    case "insecure_directory_permissions":
      return t("~/.local 或 ~/.local/bin 目录权限不安全或属主不匹配（须由当前用户拥有且不含组/其他用户写权限）；请修正目录权限后重试。");
    case "unsafe_directory":
      return t("用户主目录或 ~/.local/bin 路径包含符号链接重定向或无法安全访问，宿主已拒绝管理该路径。");
    case "unsafe_cli_path":
      return t("受保护 CLI 路径检查未通过：~/.local/bin 目录权限不安全、存在同名普通文件或指向其他位置的旧符号链接；宿主不会覆盖原文件。");
    default:
      return format("受管 CLI 路径异常（%@），宿主已拒绝安装或卸载。", escapeUntrustedText(issue, 96).text);
  }
}

export function auditDecisionLabel(decision: AIAuditDecision): string {
  switch (decision) {
    case "allowed": return t("放行", "ai.audit.decision");
    case "denied": return t("拒绝", "ai.audit.decision");
    case "failed": return t("失败", "ai.audit.decision");
    case "event": return t("事件", "ai.audit.decision");
  }
}

export function formatDurationSeconds(seconds: number): string {
  const clamped = Math.max(0, Number.isFinite(seconds) ? seconds : 0);
  if (clamped >= 60) {
    const mins = Math.floor(clamped / 60);
    const secs = Math.floor(clamped % 60);
    return `${mins}m ${String(secs).padStart(2, "0")}s`;
  }
  return `${clamped.toFixed(1)}s`;
}

/**
 * Returns the active idle auto-revoke countdown in seconds, or null when inactive (#397 / ADR-0025).
 * Trusts the backend's field presence for valid levels (so custom `idleRevokeTarget = "off"` at Read-Only
 * is preserved), while defending against legacy snapshots carrying extraneous values in Off,
 * idle-downgraded, or active-lease states.
 */
export function activeIdleSecondsRemaining(lease: AILeaseSummary): number | null {
  if (lease.activeLease != null) return null;
  if (lease.idleDowngraded) return null;
  if (lease.configuredLevel === "off" || lease.effectiveLevel === "off") return null;
  const raw = lease.idleSecondsRemaining;
  if (typeof raw !== "number" || !Number.isFinite(raw) || raw < 0) return null;
  return raw;
}

/** Returns active circuit-breaker cooldown seconds (> 0), or null when inactive/expired. */
export function activeBreakerCoolingSecondsRemaining(lease: AILeaseSummary): number | null {
  const raw = lease.breakerCoolingSecondsRemaining;
  if (typeof raw !== "number" || !Number.isFinite(raw) || raw <= 0) return null;
  return raw;
}

/**
 * Determines whether the AI Control page has at least one live countdown that needs 200ms ticking.
 * Covers renewal lease, hard stop, active idle auto-revoke, circuit-breaker cooldown, and pending approvals.
 */
export function hasActiveCountdownTimers(
  snap: AISnapshot | null,
  elapsedSinceSnapshotSec = 0,
): boolean {
  if (!snap) return false;
  const elapsed = Number.isFinite(elapsedSinceSnapshotSec) && elapsedSinceSnapshotSec > 0
    ? elapsedSinceSnapshotSec
    : 0;
  if (snap.pending.some((item) => Number.isFinite(item.secondsRemaining) && item.secondsRemaining - elapsed > 0)) {
    return true;
  }
  if (snap.lease.activeLease != null) {
    const leaseRem = snap.lease.leaseSecondsRemaining;
    const hardRem = snap.lease.hardStopSecondsRemaining;
    if (typeof leaseRem === "number" && Number.isFinite(leaseRem) && leaseRem - elapsed > 0) return true;
    if (typeof hardRem === "number" && Number.isFinite(hardRem) && hardRem - elapsed > 0) return true;
  }
  const idle = activeIdleSecondsRemaining(snap.lease);
  if (idle !== null && idle - elapsed > 0) return true;
  const breaker = activeBreakerCoolingSecondsRemaining(snap.lease);
  if (breaker !== null && breaker - elapsed > 0) return true;
  return false;
}

export function decodeButtonsHex(hex: string): number[] {
  const clean = hex.trim().replace(/^0x/i, "");
  if (!clean || !/^[0-9a-f]+$/i.test(clean)) return [];
  try {
    let bits = BigInt(`0x${clean}`);
    const pressed: number[] = [];
    for (let i = 0; i < 64 && bits !== 0n; i += 1) {
      if ((bits & 1n) !== 0n) pressed.push(i + 1);
      bits >>= 1n;
    }
    return pressed;
  } catch {
    return [];
  }
}

// ============================================================================
// Strict runtime decoders (fail-closed on malformed/missing host responses)
// ============================================================================

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function asBool(v: unknown): boolean | null {
  return typeof v === "boolean" ? v : null;
}

function asNumber(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

function asString(v: unknown): string | null {
  return typeof v === "string" ? v : null;
}

function parseLevel(v: unknown): AIPermissionLevel | null {
  return typeof v === "string" && (AI_LEVELS as readonly string[]).includes(v) ? (v as AIPermissionLevel) : null;
}

function parseMode(v: unknown): AIRobotMode | null {
  return typeof v === "string" && (AI_MODES as readonly string[]).includes(v) ? (v as AIRobotMode) : null;
}

function parseUntrustedText(v: unknown): AIUntrustedText | null {
  if (typeof v === "string") {
    return { untrusted: true, source: "unknown", truncated: false, originalByteCount: utf8ByteLength(v), text: v };
  }
  if (!isRecord(v) || typeof v.text !== "string") return null;
  return {
    untrusted: true,
    source: typeof v.source === "string" ? v.source : "unknown",
    truncated: v.truncated === true,
    originalByteCount: asNumber(v.originalByteCount) ?? utf8ByteLength(v.text),
    text: v.text,
  };
}

function parseSlotSample(v: unknown): AIVirtualSlotSample | null {
  if (!isRecord(v) || !Array.isArray(v.axes) || typeof v.buttons !== "string" || !Array.isArray(v.povs)) return null;
  const axes = v.axes.map((n) => (typeof n === "number" && Number.isFinite(n) ? n : 0));
  const povs = v.povs.map((n) => (typeof n === "number" && Number.isFinite(n) ? Math.trunc(n) : -1));
  return { axes, buttons: v.buttons, povs };
}

function parseVirtualInput(v: unknown): AIVirtualInputState | null {
  if (!isRecord(v) || typeof v.neutral !== "boolean" || !Array.isArray(v.activeSlots)) return null;
  const activeSlots: AIVirtualActiveSlot[] = [];
  for (const item of v.activeSlots) {
    if (!isRecord(item)) continue;
    const slot = asNumber(item.slot);
    const sample = parseSlotSample(item);
    if (slot === null || !sample) continue;
    activeSlots.push({ slot: Math.trunc(slot), ...sample });
  }
  return { neutral: v.neutral, activeSlots };
}

function parseActiveLease(v: unknown): AIActiveLease | undefined {
  if (!isRecord(v)) return undefined;
  const id = asNumber(v.id);
  const mode = parseMode(v.mode);
  const target = asString(v.target);
  const startedAt = asNumber(v.startedAt);
  const renewalDeadline = asNumber(v.renewalDeadline);
  const hardStopAt = asNumber(v.hardStopAt);
  const requestedDuration = asNumber(v.requestedDuration);
  if (id === null || !mode || target === null || startedAt === null || renewalDeadline === null || hardStopAt === null || requestedDuration === null) {
    return undefined;
  }
  return { id, mode, target, startedAt, renewalDeadline, hardStopAt, requestedDuration };
}

function parseGuardrails(v: unknown): AIGuardrails | null {
  if (!isRecord(v)) return null;
  const allowRealRobot = asBool(v.allowRealRobot);
  const maxEnableDurationSeconds = asNumber(v.maxEnableDurationSeconds);
  const leaseIntervalSeconds = asNumber(v.leaseIntervalSeconds);
  const maxStickMagnitude = asNumber(v.maxStickMagnitude);
  const allowVirtualInput = asBool(v.allowVirtualInput);
  const allowNT4Write = asBool(v.allowNT4Write);
  const requirePerEnableApproval = asBool(v.requirePerEnableApproval);
  const allowRestartRobotCode = asBool(v.allowRestartRobotCode);
  const allowRebootRoboRIO = asBool(v.allowRebootRoboRIO);
  const idleRevokeSeconds = asNumber(v.idleRevokeSeconds);
  if (
    allowRealRobot === null || maxEnableDurationSeconds === null || leaseIntervalSeconds === null ||
    maxStickMagnitude === null || allowVirtualInput === null || allowNT4Write === null ||
    requirePerEnableApproval === null || allowRestartRobotCode === null || allowRebootRoboRIO === null ||
    idleRevokeSeconds === null || !Array.isArray(v.allowedModes) || !Array.isArray(v.nt4WritePrefixAllowlist)
  ) {
    return null;
  }
  const allowedModes: AIRobotMode[] = [];
  for (const item of v.allowedModes) {
    const mode = parseMode(item);
    if (mode) allowedModes.push(mode);
  }
  const nt4WritePrefixAllowlist = v.nt4WritePrefixAllowlist.filter((s): s is string => typeof s === "string");
  return {
    allowRealRobot,
    maxEnableDurationSeconds,
    leaseIntervalSeconds,
    maxStickMagnitude,
    allowedModes,
    allowVirtualInput,
    allowNT4Write,
    nt4WritePrefixAllowlist,
    requirePerEnableApproval,
    allowRestartRobotCode,
    allowRebootRoboRIO,
    idleRevokeSeconds,
  };
}

export function parseAISnapshot(raw: unknown): AISnapshot | null {
  if (!isRecord(raw)) return null;
  if (!isRecord(raw.policy) || !isRecord(raw.lease) || !isRecord(raw.safety)) return null;
  const level = parseLevel(raw.policy.level);
  const guardrails = parseGuardrails(raw.policy.guardrails);
  const allowsRaw = raw.policy.allows;
  if (!level || !guardrails || !isRecord(allowsRaw)) return null;
  const policy: AIPolicyState = {
    level,
    levelSummary: typeof raw.policy.levelSummary === "string" ? raw.policy.levelSummary : "",
    guardrails,
    allows: {
      attach: allowsRaw.attach === true,
      read: allowsRaw.read === true,
      control: allowsRaw.control === true,
      realRobot: allowsRaw.realRobot === true,
    },
  };

  const configuredLevel = parseLevel(raw.lease.configuredLevel);
  const effectiveLevel = parseLevel(raw.lease.effectiveLevel);
  const idleDowngraded = asBool(raw.lease.idleDowngraded);
  const breakerRejectionsInWindow = asNumber(raw.lease.breakerRejectionsInWindow);
  if (!configuredLevel || !effectiveLevel || idleDowngraded === null || breakerRejectionsInWindow === null) return null;
  const lease: AILeaseSummary = {
    configuredLevel,
    effectiveLevel,
    idleDowngraded,
    breakerRejectionsInWindow: Math.max(0, Math.trunc(breakerRejectionsInWindow)),
    activeLease: parseActiveLease(raw.lease.activeLease),
    leaseSecondsRemaining: asNumber(raw.lease.leaseSecondsRemaining) ?? undefined,
    hardStopSecondsRemaining: asNumber(raw.lease.hardStopSecondsRemaining) ?? undefined,
    idleSecondsRemaining: asNumber(raw.lease.idleSecondsRemaining) ?? undefined,
    breakerCoolingSecondsRemaining: asNumber(raw.lease.breakerCoolingSecondsRemaining) ?? undefined,
  };

  const paused = asBool(raw.paused);
  const listening = asBool(raw.listening);
  const virtualInput = parseVirtualInput(raw.virtualInput);
  const safetyVirtual = parseVirtualInput(raw.safety.virtualInput);
  if (paused === null || listening === null || !virtualInput || !safetyVirtual) return null;

  const arbitration = raw.arbitration === "physical" || raw.arbitration === "virtual" || raw.arbitration === "neutral"
    ? raw.arbitration
    : null;
  if (!arbitration) return null;

  const s = raw.safety;
  const safety: AISafetySummary = {
    enabled: s.enabled === true,
    connected: s.connected === true,
    mode: asNumber(s.mode) ?? 0,
    lease: parseActiveLease(s.lease) ?? null,
    lastEnd: isRecord(s.lastEnd)
      ? { leaseId: asNumber(s.lastEnd.leaseId) ?? undefined, reason: asString(s.lastEnd.reason) ?? undefined }
      : null,
    virtualInput: safetyVirtual,
    globalStopReady: s.globalStopReady === true,
    estop: s.estop === true,
    remoteEstop: s.remoteEstop === true,
    watchdogHealthy: s.watchdogHealthy === true,
    monitored: s.monitored === true,
    loopback: s.loopback === true,
    paused: s.paused === true,
  };

  if (!Array.isArray(raw.sessions) || !Array.isArray(raw.pending) || !Array.isArray(raw.inputHistory) || !Array.isArray(raw.ntWrites)) {
    return null;
  }

  const sessions: AISessionInfo[] = [];
  for (const item of raw.sessions) {
    if (!isRecord(item) || typeof item.id !== "string") continue;
    const client = parseUntrustedText(item.client);
    if (client) sessions.push({ id: item.id, client });
  }

  const pending: AIPendingApproval[] = [];
  for (const item of raw.pending) {
    if (!isRecord(item) || typeof item.id !== "string" || !isRecord(item.request)) continue;
    const req = item.request;
    const secondsRemaining = asNumber(item.secondsRemaining);
    if (
      typeof req.session !== "string" ||
      typeof req.method !== "string" ||
      typeof req.target !== "string" ||
      !isRecord(req.params) ||
      secondsRemaining === null
    ) {
      continue;
    }
    pending.push({
      id: item.id,
      request: {
        session: req.session,
        method: req.method,
        target: req.target,
        params: req.params,
        leaseId: asNumber(req.leaseId),
      },
      rawParamsJson: typeof item.rawParamsJson === "string" ? item.rawParamsJson : null,
      rawRequestJson: typeof item.rawRequestJson === "string" ? item.rawRequestJson : null,
      secondsRemaining,
      untrusted: item.untrusted !== false,
    });
  }

  const inputHistory: AIInputHistoryEntry[] = [];
  for (const item of raw.inputHistory) {
    if (!isRecord(item)) continue;
    const id = asNumber(item.id);
    const slot = asNumber(item.slot);
    const session = asString(item.session);
    const requested = parseSlotSample(item.requested);
    const applied = parseSlotSample(item.applied);
    const sent = item.sent === null ? null : parseSlotSample(item.sent);
    if (id === null || slot === null || session === null || !requested || !applied) continue;
    if (item.sent !== null && sent === null) continue;
    inputHistory.push({ id, slot: Math.trunc(slot), session, requested, applied, sent });
  }

  const ntWrites: AINTWriteEntry[] = [];
  for (const item of raw.ntWrites) {
    if (!isRecord(item)) continue;
    const topic = parseUntrustedText(item.topic);
    const session = asString(item.session);
    if (!topic || session === null) continue;
    ntWrites.push({
      topic,
      session,
      untrusted: item.untrusted !== false,
      before: item.before ?? null,
      after: item.after ?? null,
    });
  }

  return {
    policy,
    lease,
    paused,
    sessions,
    listening,
    owner: asString(raw.owner),
    lastCommand: asString(raw.lastCommand),
    lastStop: asString(raw.lastStop),
    pending,
    target: asString(raw.target),
    safety,
    virtualInput,
    inputHistory,
    ntWrites,
    arbitration,
  };
}

export function parseAuditRecord(item: unknown): AIAuditRecord | null {
  if (!isRecord(item)) return null;
  const seq = asNumber(item.seq);
  const time = asNumber(item.time);
  const session = asString(item.session);
  const action = asString(item.action);
  const decision = item.decision === "allowed" || item.decision === "denied" || item.decision === "failed" || item.decision === "event"
    ? item.decision
    : null;
  if (seq === null || !Number.isInteger(seq) || time === null || session === null || action === null || !decision) {
    return null;
  }
  return {
    seq,
    time,
    session,
    action,
    params: item.params ?? null,
    decision,
    errorCode: asString(item.errorCode) ?? undefined,
    reason: asString(item.reason) ?? undefined,
  };
}

function canonicalJSONString(value: unknown): string {
  if (value === null || value === undefined) return "null";
  if (typeof value === "number") return Number.isFinite(value) ? JSON.stringify(value) : "null";
  if (typeof value === "boolean" || typeof value === "string") return JSON.stringify(value);
  if (Array.isArray(value)) {
    return `[${value.map((item) => canonicalJSONString(item)).join(",")}]`;
  }
  if (typeof value === "object") {
    const obj = value as Record<string, unknown>;
    const keys = Object.keys(obj).filter((k) => obj[k] !== undefined).sort();
    return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJSONString(obj[k])}`).join(",")}}`;
  }
  return "null";
}

function hashText64Hex(input: string): string {
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b9;
  for (let i = 0; i < input.length; i += 1) {
    const ch = input.charCodeAt(i);
    h1 ^= ch;
    h1 = Math.imul(h1, 0x01000193);
    h2 ^= ch + (i & 0xff);
    h2 = Math.imul(h2, 0x85ebca6b);
  }
  return `${(h1 >>> 0).toString(16).padStart(8, "0")}${(h2 >>> 0).toString(16).padStart(8, "0")}`;
}

export function auditRecordCanonicalJSON(record: AIAuditRecord): string {
  return canonicalJSONString({
    seq: record.seq,
    time: record.time,
    session: record.session,
    action: record.action,
    params: record.params ?? null,
    decision: record.decision,
    ...(record.errorCode !== undefined ? { errorCode: record.errorCode } : {}),
    ...(record.reason !== undefined ? { reason: record.reason } : {}),
  });
}

export function parseExportedAuditRecords(jsonl: string): AIAuditRecord[] | null {
  const lines = jsonl.split("\n").filter((line) => line.length > 0);
  const records: AIAuditRecord[] = [];
  for (const line of lines) {
    try {
      const parsed = JSON.parse(line) as unknown;
      const record = parseAuditRecord(parsed);
      if (!record) return null;
      records.push(record);
    } catch {
      return null;
    }
  }
  return records;
}

export function auditRecordsMatch(
  displayed: readonly AIAuditRecord[],
  exported: readonly AIAuditRecord[],
): boolean {
  if (displayed.length !== exported.length) return false;
  for (let i = 0; i < displayed.length; i += 1) {
    if (auditRecordCanonicalJSON(displayed[i]) !== auditRecordCanonicalJSON(exported[i])) {
      return false;
    }
  }
  return true;
}

/** Builds deterministic, unique React keys for an audit page even when legacy logs repeat seq numbers. */
export function buildAuditRowKeys(records: readonly AIAuditRecord[]): string[] {
  const seen = new Map<string, number>();
  return records.map((rec) => {
    const base = `${rec.seq}:${hashText64Hex(auditRecordCanonicalJSON(rec))}`;
    const occ = seen.get(base) ?? 0;
    seen.set(base, occ + 1);
    return `${base}:${occ}`;
  });
}

/** Builds unique row data-testid values while preserving ai-audit-row-<seq> for the first occurrence. */
export function buildAuditRowTestIds(records: readonly AIAuditRecord[]): string[] {
  const seenSeq = new Map<number, number>();
  return records.map((rec) => {
    const occ = seenSeq.get(rec.seq) ?? 0;
    seenSeq.set(rec.seq, occ + 1);
    return occ === 0 ? `ai-audit-row-${rec.seq}` : `ai-audit-row-${rec.seq}-${occ + 1}`;
  });
}

export function parseAuditPage(raw: unknown): AIAuditPage | null {
  if (!isRecord(raw) || !Array.isArray(raw.records)) return null;
  const nextBefore = raw.nextBefore === null || raw.nextBefore === undefined ? null : asNumber(raw.nextBefore);
  if (raw.nextBefore !== null && raw.nextBefore !== undefined && nextBefore === null) return null;
  const records: AIAuditRecord[] = [];
  for (const item of raw.records) {
    const record = parseAuditRecord(item);
    if (record) records.push(record);
  }
  return { records, nextBefore };
}

export function parseAuditExport(raw: unknown): AIAuditExport | null {
  if (!isRecord(raw) || typeof raw.jsonl !== "string") return null;
  const nextBefore = raw.nextBefore === null || raw.nextBefore === undefined ? null : asNumber(raw.nextBefore);
  if (raw.nextBefore !== null && raw.nextBefore !== undefined && nextBefore === null) return null;
  return { jsonl: raw.jsonl, nextBefore };
}

export function parseCLIHealth(raw: unknown): AICLIHealthReport | null {
  if (!isRecord(raw)) return null;
  const installed = asBool(raw.installed);
  const binaryAvailable = asBool(raw.binaryAvailable);
  const onPath = asBool(raw.onPath);
  const shadowed = asBool(raw.shadowed);
  const healthy = asBool(raw.healthy);
  const listening = asBool(raw.listening);
  const tokenReady = asBool(raw.tokenReady);
  const authenticatedSessions = asNumber(raw.authenticatedSessions);
  let pathIssue: string | null = null;
  if (raw.pathIssue !== undefined && raw.pathIssue !== null) {
    const parsedIssue = asString(raw.pathIssue);
    if (parsedIssue === null) return null;
    pathIssue = parsedIssue;
  }
  if (
    installed === null || binaryAvailable === null || onPath === null || shadowed === null ||
    healthy === null || listening === null || tokenReady === null || authenticatedSessions === null
  ) {
    return null;
  }
  return {
    installed,
    binaryAvailable,
    onPath,
    shadowed,
    healthy,
    pathIssue,
    listening,
    tokenReady,
    authenticatedSessions: Math.max(0, Math.trunc(authenticatedSessions)),
  };
}

function decodeEnvelope<T>(raw: unknown, parser: (data: unknown) => T | null): AIResult<T> {
  if (!isRecord(raw) || typeof raw.ok !== "boolean") {
    return { ok: false, error: { code: "INVALID_RESPONSE", reason: "malformed_host_response" } };
  }
  if (!raw.ok) {
    const err = isRecord(raw.error) ? raw.error : {};
    return {
      ok: false,
      error: {
        code: typeof err.code === "string" ? err.code : "UNAVAILABLE",
        reason: typeof err.reason === "string" ? err.reason : "desktop_unavailable",
        missing: typeof err.missing === "string" ? err.missing : undefined,
      },
    };
  }
  const parsed = parser(raw.data);
  if (parsed === null) {
    return { ok: false, error: { code: "INVALID_RESPONSE", reason: "malformed_host_response" } };
  }
  return { ok: true, data: parsed };
}

async function callFixed<T>(command: (typeof AI_COMMANDS)[number], args: Record<string, unknown> | undefined, parser: (data: unknown) => T | null): Promise<AIResult<T>> {
  try {
    const raw = args ? await invoke<unknown>(command, args) : await invoke<unknown>(command);
    return decodeEnvelope(raw, parser);
  } catch {
    return { ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } };
  }
}

export function validateAuditPageArgs(
  before?: number,
  limit?: number,
): { ok: true; args: Record<string, unknown> } | { ok: false; error: AIHostError } {
  const args: Record<string, unknown> = {};
  if (before !== undefined) {
    if (typeof before !== "number" || !Number.isSafeInteger(before) || before <= 0) {
      return { ok: false, error: { code: "INVALID_ARGUMENT", reason: "invalid_page" } };
    }
    args.before = before;
  }
  if (limit !== undefined) {
    if (typeof limit !== "number" || !Number.isInteger(limit) || limit < 1 || limit > 100) {
      return { ok: false, error: { code: "INVALID_ARGUMENT", reason: "invalid_page" } };
    }
    args.limit = limit;
  }
  return { ok: true, args };
}

/** Strictly typed wrappers around the 12 fixed Tauri AI commands (ADR-0025 §4). */
export const aiClient = {
  snapshot: () => callFixed("ai_snapshot", undefined, parseAISnapshot),
  policyUpdate: (policy: AIPolicyInput) => callFixed("ai_policy_update", { policy }, parseAISnapshot),
  listen: () => callFixed("ai_listen", undefined, parseAISnapshot),
  decide: (requestId: string, approve: boolean) => callFixed("ai_decide", { requestId, approve }, parseAISnapshot),
  pause: () => callFixed("ai_pause", undefined, parseAISnapshot),
  resume: () => callFixed("ai_resume", undefined, parseAISnapshot),
  cutoff: () => callFixed("ai_cutoff", undefined, parseAISnapshot),
  auditPage: (before?: number, limit?: number) => {
    const validated = validateAuditPageArgs(before, limit);
    if (!validated.ok) return Promise.resolve(validated);
    return callFixed("ai_audit_page", validated.args, parseAuditPage);
  },
  auditExport: (before?: number, limit?: number) => {
    const validated = validateAuditPageArgs(before, limit);
    if (!validated.ok) return Promise.resolve(validated);
    return callFixed("ai_audit_export", validated.args, parseAuditExport);
  },
  cliHealth: () => callFixed("ai_cli_health", undefined, parseCLIHealth),
  cliInstall: () => callFixed("ai_cli_install", undefined, parseCLIHealth),
  cliUninstall: () => callFixed("ai_cli_uninstall", undefined, parseCLIHealth),
};

// ============================================================================
// Persistent cross-page badge & sidebar indicator derivation
// ============================================================================

export type AIBadgeTone = "neutral" | "accent" | "success" | "warning" | "danger";

export type AIActionKind = "normal" | "pause" | "cutoff";

export interface AIActionOptions {
  priority?: "normal" | "stop";
  kind?: AIActionKind;
}

export interface AIHostStateView {
  snapshot: AISnapshot | null;
  loading: boolean;
  stale: boolean;
  staleSeconds: number;
  lastUpdatedAt: number | null;
  loadError: AIHostError | null;
  actionError: AIHostError | null;
  busy: boolean;
  stopping?: boolean;
  refresh: () => Promise<void>;
  applySnapshotResult: (result: AIResult<AISnapshot>) => boolean;
  runSnapshotAction: (
    action: () => Promise<AIResult<AISnapshot>>,
    options?: AIActionOptions,
  ) => Promise<AIResult<AISnapshot>>;
  clearActionError: () => void;
}

export interface AIBadgePresentation {
  tone: AIBadgeTone;
  symbol: string;
  label: string;
  tooltip: string;
}

export function deriveAIBadge(
  host: Pick<AIHostStateView, "snapshot" | "loading" | "stale" | "loadError"> &
    Partial<Pick<AIHostStateView, "actionError" | "stopping">>,
): AIBadgePresentation {
  if (host.actionError?.action === "cutoff") {
    return {
      tone: "danger",
      symbol: "exclamationmark.triangle.fill",
      label: t("AI 切断失败"),
      tooltip: `${t("紧急切断失败")} · ${errorReasonMessage(host.actionError.reason, host.actionError.code)} — ${t("点击打开「AI 控制与权限」")}`,
    };
  }
  if (host.actionError?.action === "pause") {
    return {
      tone: "danger",
      symbol: "exclamationmark.triangle.fill",
      label: t("AI 暂停失败"),
      tooltip: `${t("暂停 AI 失败")} · ${errorReasonMessage(host.actionError.reason, host.actionError.code)} — ${t("点击打开「AI 控制与权限」")}`,
    };
  }
  if (host.stopping) {
    return {
      tone: "warning",
      symbol: "pause",
      label: t("AI 停机中"),
      tooltip: `${t("正在执行停机操作")} — ${t("点击打开「AI 控制与权限」")}`,
    };
  }
  if (host.loadError && !host.snapshot) {
    return {
      tone: "danger",
      symbol: "exclamationmark.triangle.fill",
      label: t("AI 异常"),
      tooltip: `${errorReasonMessage(host.loadError.reason, host.loadError.code)} — ${t("点击打开「AI 控制与权限」")}`,
    };
  }
  if (host.stale) {
    return {
      tone: "warning",
      symbol: "exclamationmark.triangle.fill",
      label: t("AI 快照过期"),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  const snap = host.snapshot;
  if (!snap) {
    return {
      tone: "neutral",
      symbol: "cpu",
      label: host.loading ? t("AI 检测中") : t("AI 已关闭"),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.pending.length > 0) {
    return {
      tone: "warning",
      symbol: "exclamationmark.triangle.fill",
      label: format("AI 待审批 · %d", snap.pending.length),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.owner !== null && snap.safety.enabled) {
    const remaining = snap.lease.hardStopSecondsRemaining ?? snap.lease.leaseSecondsRemaining;
    const label = remaining != null
      ? format("AI 控车中 · %@s", Math.max(0, remaining).toFixed(1))
      : t("AI 控车中");
    return {
      tone: "danger",
      symbol: "cpu",
      label,
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.paused) {
    return {
      tone: "warning",
      symbol: "pause",
      label: t("AI 已暂停"),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if ((snap.lease.breakerCoolingSecondsRemaining ?? 0) > 0) {
    return {
      tone: "warning",
      symbol: "exclamationmark.triangle.fill",
      label: t("AI 熔断冷却"),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.sessions.length > 0) {
    return {
      tone: "accent",
      symbol: "cpu",
      label: format("AI 已接入 · %d", snap.sessions.length),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.listening) {
    return {
      tone: "accent",
      symbol: "cpu",
      label: format("AI 监听中 · %@", levelLabel(snap.lease.effectiveLevel)),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  if (snap.policy.level !== "off") {
    return {
      tone: "warning",
      symbol: "cpu",
      label: format("AI 未监听 · %@", levelLabel(snap.policy.level)),
      tooltip: t("点击打开「AI 控制与权限」"),
    };
  }
  return {
    tone: "neutral",
    symbol: "cpu",
    label: t("AI 已关闭"),
    tooltip: t("点击打开「AI 控制与权限」"),
  };
}

export function deriveAINavIndicator(
  host?: Pick<AIHostStateView, "snapshot" | "stale" | "loadError"> &
    Partial<Pick<AIHostStateView, "actionError" | "stopping">>,
): "active" | "warning" | "live" | "danger" | undefined {
  if (!host) return undefined;
  if (host.actionError?.action === "cutoff" || host.actionError?.action === "pause") return "danger";
  if (host.stopping) return "warning";
  if (host.loadError && !host.snapshot) return "danger";
  if (host.stale) return "warning";
  const snap = host.snapshot;
  if (!snap) return undefined;
  if (snap.pending.length > 0 || (snap.owner !== null && snap.safety.enabled)) return "danger";
  if (snap.paused || snap.lease.idleDowngraded || (snap.lease.breakerCoolingSecondsRemaining ?? 0) > 0) return "warning";
  if (snap.sessions.length > 0) return "live";
  if (snap.listening || snap.policy.level !== "off") return "active";
  return undefined;
}
