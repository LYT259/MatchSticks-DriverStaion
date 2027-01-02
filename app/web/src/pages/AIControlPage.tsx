import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  AI_APPROVAL_TTL_SECONDS,
  AI_GUARDRAIL_LIMITS,
  AI_LEVELS,
  AI_MODES,
  AI_PHASE3_ENABLED_LEVELS,
  activeBreakerCoolingSecondsRemaining,
  activeIdleSecondsRemaining,
  aiClient,
  approvalIntegrityMessage,
  auditDecisionLabel,
  auditRecordsMatch,
  buildAuditRowKeys,
  buildAuditRowTestIds,
  buildPolicyInput,
  classifyPolicyChange,
  cliPathIssueMessage,
  decodeButtonsHex,
  errorCodeLabel,
  errorReasonMessage,
  escapeUntrustedText,
  formatDurationSeconds,
  formatNT4Value,
  formatUntrustedEnvelope,
  formatUntrustedJSON,
  hasActiveCountdownTimers,
  inspectApprovalParams,
  levelDescription,
  levelLabel,
  modeLabel,
  niModeLabel,
  parseExportedAuditRecords,
  presetGuardrails,
  stopReasonLabel,
  utf8ByteLength,
  validatePolicyDraft,
  type AIAuditDecision,
  type AIAuditPage,
  type AICLIHealthReport,
  type AIGuardrails,
  type AIHostError,
  type AIHostStateView,
  type AIPermissionLevel,
  type AIPolicyDraft,
  type AIRobotMode,
  type AISnapshot,
  type AIVirtualSlotSample,
} from "../ai";
import { useAIHost } from "../aiHost";
import { Panel } from "../components/Panel";
import { format, t } from "../i18n";
import { isReferenceMode } from "../reference";
import { Symbol } from "../symbols/Symbol";
import type { PageProps } from "./types";
import "./AIControl.css";

export interface AIControlPageExportFixture {
  jsonl: string;
  lines: number;
  bytes: number;
  delivery: "picker" | "download" | "preview";
  showPreview?: boolean;
  copied?: boolean;
}

export interface AIControlPageFixtures {
  auditPage?: AIAuditPage | null;
  auditLimit?: number;
  auditError?: AIHostError | null;
  exportState?: AIControlPageExportFixture | null;
  exportError?: AIHostError | null;
  cliHealth?: AICLIHealthReport | null;
  cliError?: AIHostError | null;
  cliStale?: boolean;
}

export interface AIControlPageProps extends PageProps {
  hostOverride?: AIHostStateView;
  fixtures?: AIControlPageFixtures;
}

type BadgeTone = "success" | "warning" | "danger" | "neutral" | "accent";

function StatusBadge({ tone, symbol, children, testId }: {
  tone: BadgeTone; symbol?: string; children: string; testId?: string;
}) {
  const cls = tone === "accent" ? "badge ai-badge-accent" : `badge tone-${tone}`;
  return (
    <span className={cls} data-testid={testId}>
      {symbol ? <Symbol name={symbol} size={11} weight="medium" /> : null}
      {children}
    </span>
  );
}

function ToggleSwitch({ checked, disabled, label, onChange, testId }: {
  checked: boolean; disabled?: boolean; label: string; onChange: (next: boolean) => void; testId: string;
}) {
  return (
    <button
      type="button"
      className={`ai-switch${checked ? " on" : ""}`}
      role="switch"
      aria-checked={checked}
      aria-label={label}
      disabled={disabled}
      data-testid={testId}
      onClick={() => { if (!disabled) onChange(!checked); }}
    >
      <span className="ai-switch-knob" />
    </button>
  );
}

function formatSlotSample(sample: AIVirtualSlotSample): { axesText: string; buttonsText: string; povsText: string } {
  const activeAxes = sample.axes
    .map((v, idx) => (Math.abs(v) > 1e-5 ? `A${idx}:${v.toFixed(2)}` : null))
    .filter((item): item is string => item !== null);
  const axesText = activeAxes.length > 0 ? activeAxes.join(" ") : "0.00";
  const pressed = decodeButtonsHex(sample.buttons);
  const buttonsText = pressed.length > 0
    ? `0x${sample.buttons.toUpperCase()} (#${pressed.join(",#")})`
    : t("无按键");
  const activePovs = sample.povs
    .map((deg, idx) => (deg >= 0 ? `P${idx}:${deg}°` : null))
    .filter((item): item is string => item !== null);
  const povsText = activePovs.length > 0 ? activePovs.join(" ") : "—";
  return { axesText, buttonsText, povsText };
}

function sampleWasClamped(requested: AIVirtualSlotSample, applied: AIVirtualSlotSample): boolean {
  const len = Math.max(requested.axes.length, applied.axes.length);
  for (let i = 0; i < len; i += 1) {
    const r = requested.axes[i] ?? 0;
    const a = applied.axes[i] ?? 0;
    if (Math.abs(r - a) > 1e-4) return true;
  }
  return false;
}

function formatAuditTime(epochSeconds: number): string {
  if (!Number.isFinite(epochSeconds) || epochSeconds <= 0) return "—";
  const d = new Date(epochSeconds * 1000);
  const pad = (n: number, w = 2) => String(n).padStart(w, "0");
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}.${pad(d.getMilliseconds(), 3)}`;
}

/** Saves JSONL via File System Access save dialog when available, otherwise triggers Blob download. */
export async function saveJSONLFile(jsonl: string, filename: string): Promise<"picker" | "download" | "preview"> {
  if (typeof window !== "undefined") {
    const pickerHost = window as unknown as {
      showSaveFilePicker?: (opts: unknown) => Promise<{
        createWritable: () => Promise<{ write: (data: string) => Promise<void>; close: () => Promise<void> }>;
      }>;
    };
    if (typeof pickerHost.showSaveFilePicker === "function") {
      try {
        const handle = await pickerHost.showSaveFilePicker({
          suggestedName: filename,
          types: [{ description: "JSON Lines", accept: { "application/x-ndjson": [".jsonl"] } }],
        });
        const writable = await handle.createWritable();
        await writable.write(jsonl);
        await writable.close();
        return "picker";
      } catch {
        return "preview";
      }
    }
  }
  if (typeof document !== "undefined" && typeof URL !== "undefined" && typeof URL.createObjectURL === "function" && typeof Blob !== "undefined") {
    try {
      const blob = new Blob([jsonl], { type: "application/x-ndjson;charset=utf-8" });
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement("a");
      anchor.href = url;
      anchor.download = filename;
      anchor.rel = "noopener";
      document.body.appendChild(anchor);
      anchor.click();
      document.body.removeChild(anchor);
      window.setTimeout(() => URL.revokeObjectURL(url), 1000);
      return "download";
    } catch {
      return "preview";
    }
  }
  return "preview";
}

function defaultExportFilename(): string {
  const now = new Date();
  const pad = (n: number) => String(n).padStart(2, "0");
  return `msds-ai-audit-${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}.jsonl`;
}

function toDraft(snapshot: AISnapshot): AIPolicyDraft {
  return {
    level: snapshot.policy.level,
    guardrails: {
      ...snapshot.policy.guardrails,
      allowedModes: [...snapshot.policy.guardrails.allowedModes],
      nt4WritePrefixAllowlist: [...snapshot.policy.guardrails.nt4WritePrefixAllowlist],
    },
  };
}

function draftKey(snapshot: AISnapshot | null): string {
  if (!snapshot) return "";
  return JSON.stringify({ level: snapshot.policy.level, guardrails: snapshot.policy.guardrails });
}

export function AIControlPage({ onNavigate, hostOverride, fixtures }: AIControlPageProps) {
  const contextHost = useAIHost();
  const host = hostOverride ?? contextHost;
  const snap = host.snapshot;
  const reference = isReferenceMode() || Boolean(fixtures);

  // Collapsible drawer states: default collapsed to minimize scroll height and visual noise.
  const [guardrailsOpen, setGuardrailsOpen] = useState(false);
  const [auditOpen, setAuditOpen] = useState(false);
  const [cliOpen, setCliOpen] = useState(false);

  // Policy draft state: edits never auto-submit; explicit "Apply Policy" is required.
  const [draft, setDraft] = useState<AIPolicyDraft>(() =>
    snap ? toDraft(snap) : { level: "off", guardrails: presetGuardrails("off") },
  );
  const [dirty, setDirty] = useState(false);
  const [lastSyncedKey, setLastSyncedKey] = useState(() => draftKey(snap));
  const [externalPolicyChanged, setExternalPolicyChanged] = useState(false);
  const [prefixInput, setPrefixInput] = useState("");
  const [prefixError, setPrefixError] = useState("");
  const [expandedApprovals, setExpandedApprovals] = useState<Record<string, boolean>>({});
  const [fullBindingApprovals, setFullBindingApprovals] = useState<Record<string, boolean>>({});
  const [copiedApprovalId, setCopiedApprovalId] = useState<string | null>(null);

  // Sync draft when live policy updates and user has no unsaved local edits.
  const liveKey = draftKey(snap);
  useEffect(() => {
    if (!snap || liveKey === lastSyncedKey) return;
    if (!dirty) {
      setDraft(toDraft(snap));
      setLastSyncedKey(liveKey);
      setExternalPolicyChanged(false);
    } else {
      setExternalPolicyChanged(true);
    }
  }, [dirty, lastSyncedKey, liveKey, snap]);

  // Local monotonic countdown interpolation (counts strictly down, never extends backend deadlines).
  const [clockNow, setClockNow] = useState(() => Date.now());
  const elapsedSinceSnapshotSec =
    !reference && host.lastUpdatedAt !== null ? Math.max(0, (clockNow - host.lastUpdatedAt) / 1000) : 0;
  const baseIdleRemain = snap ? activeIdleSecondsRemaining(snap.lease) : null;
  const baseBreakerRemain = snap ? activeBreakerCoolingSecondsRemaining(snap.lease) : null;
  const hasTickingTimers = Boolean(
    !reference &&
      host.lastUpdatedAt !== null &&
      hasActiveCountdownTimers(snap, elapsedSinceSnapshotSec),
  );
  useEffect(() => {
    if (!hasTickingTimers) return;
    const id = window.setInterval(() => setClockNow(Date.now()), 200);
    return () => window.clearInterval(id);
  }, [hasTickingTimers]);

  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  // Audit log pagination, current-page filter & JSONL export state
  const initialAuditLimit =
    fixtures?.auditLimit !== undefined && Number.isInteger(fixtures.auditLimit) && fixtures.auditLimit >= 1 && fixtures.auditLimit <= 100
      ? fixtures.auditLimit
      : 50;
  const [auditQuery, setAuditQuery] = useState<{
    stack: (number | undefined)[];
    limit: number;
    nonce: number;
  }>({ stack: [undefined], limit: initialAuditLimit, nonce: 0 });
  const [auditDecisionFilter, setAuditDecisionFilter] = useState<"all" | AIAuditDecision>("all");
  const auditReqSeqRef = useRef(0);
  const exportReqSeqRef = useRef(0);
  const [auditView, setAuditView] = useState<{
    page: AIAuditPage | null;
    requestedBefore: number | undefined;
    requestedLimit: number;
  }>({
    page: fixtures?.auditPage ?? null,
    requestedBefore: undefined,
    requestedLimit: initialAuditLimit,
  });
  const auditPage = auditView.page;
  const [auditLoading, setAuditLoading] = useState<boolean>(false);
  const [auditError, setAuditError] = useState<AIHostError | null>(fixtures?.auditError ?? null);
  const [exporting, setExporting] = useState<boolean>(false);
  const [exportState, setExportState] = useState<{
    jsonl: string;
    lines: number;
    bytes: number;
    delivery: "picker" | "download" | "preview";
    showPreview: boolean;
    copied: boolean;
  } | null>(
    fixtures?.exportState
      ? {
          ...fixtures.exportState,
          showPreview: Boolean(fixtures.exportState.showPreview),
          copied: Boolean(fixtures.exportState.copied),
        }
      : null,
  );
  const [exportError, setExportError] = useState<AIHostError | null>(fixtures?.exportError ?? null);

  const auditLimit = auditQuery.limit;
  const auditCursorStack = auditQuery.stack;
  const currentAuditBefore = auditCursorStack[auditCursorStack.length - 1];

  const resetAuditToFirstPage = useCallback(() => {
    setAuditQuery((prev) => ({ stack: [undefined], limit: prev.limit, nonce: prev.nonce + 1 }));
  }, []);

  useEffect(() => {
    if (reference) return;
    const reqId = ++auditReqSeqRef.current;
    exportReqSeqRef.current += 1;
    setExporting(false);
    setExportState(null);
    setExportError(null);
    setAuditLoading(true);
    void (async () => {
      const res = await aiClient.auditPage(currentAuditBefore, auditLimit);
      if (!mountedRef.current || reqId !== auditReqSeqRef.current) return;
      setAuditLoading(false);
      if (res.ok) {
        setAuditView({
          page: res.data,
          requestedBefore: currentAuditBefore,
          requestedLimit: auditLimit,
        });
        setAuditError(null);
      } else {
        setAuditError(res.error);
      }
    })();
  }, [auditLimit, auditQuery.nonce, currentAuditBefore, reference]);

  const handleAuditRefresh = () => {
    resetAuditToFirstPage();
  };

  const handleAuditNext = () => {
    if (!auditPage || auditPage.nextBefore === null) return;
    const nextCursor = auditPage.nextBefore;
    setAuditQuery((prev) => ({ ...prev, stack: [...prev.stack, nextCursor], nonce: prev.nonce + 1 }));
  };

  const handleAuditPrev = () => {
    setAuditQuery((prev) =>
      prev.stack.length <= 1 ? prev : { ...prev, stack: prev.stack.slice(0, -1), nonce: prev.nonce + 1 },
    );
  };

  const handleAuditLimitChange = (nextLimit: number) => {
    if (!Number.isInteger(nextLimit) || nextLimit < 1 || nextLimit > 100) return;
    setAuditQuery((prev) => ({ stack: [undefined], limit: nextLimit, nonce: prev.nonce + 1 }));
  };

  const handleAuditExport = async () => {
    if (reference || !auditPage || auditError !== null) return;
    const displayedRecords = auditPage.records;
    if (displayedRecords.length === 0) {
      setExportError(null);
      setExportState({ jsonl: "", lines: 0, bytes: 0, delivery: "preview", showPreview: false, copied: false });
      return;
    }
    const anchorBefore =
      auditView.requestedBefore !== undefined
        ? auditView.requestedBefore
        : displayedRecords[0].seq + 1;
    const anchorLimit = auditView.requestedLimit;
    const exportId = ++exportReqSeqRef.current;
    setExporting(true);
    setExportError(null);
    const res = await aiClient.auditExport(anchorBefore, anchorLimit);
    if (!mountedRef.current || exportId !== exportReqSeqRef.current) return;
    setExporting(false);
    if (!res.ok) {
      setExportError(res.error);
      setExportState(null);
      return;
    }
    const jsonl = res.data.jsonl;
    const exportedRecords = parseExportedAuditRecords(jsonl);
    if (!exportedRecords || !auditRecordsMatch(displayedRecords, exportedRecords)) {
      setExportError({ code: "CONFLICT", reason: "audit_export_page_mismatch" });
      setExportState(null);
      return;
    }
    const lines = exportedRecords.length;
    const bytes = utf8ByteLength(jsonl);
    const delivery = await saveJSONLFile(jsonl, defaultExportFilename());
    if (!mountedRef.current || exportId !== exportReqSeqRef.current) return;
    setExportState({ jsonl, lines, bytes, delivery, showPreview: delivery === "preview", copied: false });
  };

  const handleCopyExport = async () => {
    if (!exportState || !exportState.jsonl) return;
    try {
      await navigator.clipboard.writeText(exportState.jsonl);
      if (!mountedRef.current) return;
      setExportState((prev) => (prev ? { ...prev, copied: true } : prev));
    } catch {
      if (!mountedRef.current) return;
      setExportState((prev) => (prev ? { ...prev, showPreview: true } : prev));
    }
  };

  // CLI install & health check state (with out-of-order guard & explicit stale tracking)
  const [cliHealth, setCliHealth] = useState<AICLIHealthReport | null>(fixtures?.cliHealth ?? null);
  const [cliLoading, setCliLoading] = useState<boolean>(false);
  const [cliError, setCliError] = useState<AIHostError | null>(fixtures?.cliError ?? null);
  const [cliStale, setCliStale] = useState<boolean>(Boolean(fixtures?.cliStale));
  const cliReqSeqRef = useRef(0);
  const cliHealthRef = useRef<AICLIHealthReport | null>(fixtures?.cliHealth ?? null);

  const runCLIAction = useCallback(async (action: "health" | "install" | "uninstall") => {
    if (reference || !mountedRef.current) return;
    const reqId = ++cliReqSeqRef.current;
    setCliLoading(true);
    const res = action === "health"
      ? await aiClient.cliHealth()
      : action === "install"
        ? await aiClient.cliInstall()
        : await aiClient.cliUninstall();
    if (!mountedRef.current || reqId !== cliReqSeqRef.current) return;
    setCliLoading(false);
    if (res.ok) {
      cliHealthRef.current = res.data;
      setCliHealth(res.data);
      setCliError(null);
      setCliStale(false);
    } else {
      setCliError(res.error);
      if (cliHealthRef.current !== null) {
        setCliStale(true);
      }
    }
  }, [reference]);

  useEffect(() => {
    if (reference) return;
    void runCLIAction("health");
  }, [reference, runCLIAction]);

  // Keep CLI health synchronized when live snapshot transitions listener/session/policy state.
  const cliSyncKey = snap ? `${snap.listening ? 1 : 0}:${snap.sessions.length}:${snap.policy.level}` : null;
  const prevCliSyncKeyRef = useRef<string | null>(cliSyncKey);
  useEffect(() => {
    if (reference || cliSyncKey === null) return;
    if (prevCliSyncKeyRef.current === null) {
      prevCliSyncKeyRef.current = cliSyncKey;
      return;
    }
    if (prevCliSyncKeyRef.current !== cliSyncKey) {
      prevCliSyncKeyRef.current = cliSyncKey;
      void runCLIAction("health");
    }
  }, [cliSyncKey, reference, runCLIAction]);

  // Policy draft editing helpers (explicit local edits only)
  const selectLevel = (level: AIPermissionLevel) => {
    if (!AI_PHASE3_ENABLED_LEVELS.has(level)) return;
    setDraft({ level, guardrails: presetGuardrails(level) });
    setDirty(true);
    setPrefixError("");
  };

  const updateGuardrail = <K extends keyof AIGuardrails>(key: K, value: AIGuardrails[K]) => {
    setDraft((prev) => ({
      ...prev,
      guardrails: { ...prev.guardrails, [key]: value },
    }));
    setDirty(true);
  };

  const toggleAllowedMode = (mode: AIRobotMode) => {
    if (mode === "practice") return;
    setDraft((prev) => {
      const exists = prev.guardrails.allowedModes.includes(mode);
      const nextModes = exists
        ? prev.guardrails.allowedModes.filter((m) => m !== mode)
        : [...prev.guardrails.allowedModes, mode];
      return { ...prev, guardrails: { ...prev.guardrails, allowedModes: nextModes } };
    });
    setDirty(true);
  };

  const handleAddPrefix = () => {
    const trimmed = prefixInput.trim();
    if (!trimmed || utf8ByteLength(trimmed) > AI_GUARDRAIL_LIMITS.maxWritePrefixBytes) {
      setPrefixError(t("单条 NT4 前缀不能为空且不能超过 128 字节。"));
      return;
    }
    if (draft.guardrails.nt4WritePrefixAllowlist.includes(trimmed)) {
      setPrefixError(t("该前缀已存在。"));
      return;
    }
    if (draft.guardrails.nt4WritePrefixAllowlist.length >= AI_GUARDRAIL_LIMITS.maxWritePrefixes) {
      setPrefixError(t("NT4 前缀白名单最多 64 条。"));
      return;
    }
    updateGuardrail("nt4WritePrefixAllowlist", [...draft.guardrails.nt4WritePrefixAllowlist, trimmed]);
    setPrefixInput("");
    setPrefixError("");
  };

  const handleRemovePrefix = (targetPrefix: string) => {
    updateGuardrail(
      "nt4WritePrefixAllowlist",
      draft.guardrails.nt4WritePrefixAllowlist.filter((p) => p !== targetPrefix),
    );
    setPrefixError("");
  };

  const handleResetToPreset = () => {
    setDraft((prev) => ({ level: prev.level, guardrails: presetGuardrails(prev.level) }));
    setDirty(true);
    setPrefixError("");
  };

  const handleRevertDraft = () => {
    if (!snap) return;
    setDraft(toDraft(snap));
    setDirty(false);
    setLastSyncedKey(liveKey);
    setExternalPolicyChanged(false);
    setPrefixError("");
  };

  const validationErrors = useMemo(() => validatePolicyDraft(draft), [draft]);
  const changeSummary = useMemo(
    () => (snap ? classifyPolicyChange(snap.policy, draft, snap.lease.effectiveLevel) : { changed: true, isRelaxation: false, isTightening: false, isStandardRevoke: false }),
    [draft, snap],
  );

  // Explicit user actions
  const handleApplyPolicy = async () => {
    if (validationErrors.length > 0) return;
    const payload = buildPolicyInput(draft);
    const res = await host.runSnapshotAction(() => aiClient.policyUpdate(payload), { priority: "normal", kind: "normal" });
    if (!mountedRef.current) return;
    if (res.ok) {
      setDraft(toDraft(res.data));
      setDirty(false);
      setLastSyncedKey(draftKey(res.data));
      setExternalPolicyChanged(false);
      void runCLIAction("health");
    }
  };

  const handleListen = async () => {
    const res = await host.runSnapshotAction(() => aiClient.listen(), { priority: "normal", kind: "normal" });
    if (!mountedRef.current) return;
    if (res.ok) {
      void runCLIAction("health");
      resetAuditToFirstPage();
    }
  };

  const handlePause = async () => {
    const res = await host.runSnapshotAction(() => aiClient.pause(), { priority: "stop", kind: "pause" });
    if (!mountedRef.current) return;
    if (res.ok) {
      void runCLIAction("health");
    }
  };

  const handleResume = async () => {
    const res = await host.runSnapshotAction(() => aiClient.resume(), { priority: "normal", kind: "normal" });
    if (!mountedRef.current) return;
    if (res.ok) {
      void runCLIAction("health");
    }
  };

  const handleCutoff = async () => {
    const res = await host.runSnapshotAction(() => aiClient.cutoff(), { priority: "stop", kind: "cutoff" });
    if (!mountedRef.current) return;
    if (res.ok) {
      setDraft(toDraft(res.data));
      setDirty(false);
      setLastSyncedKey(draftKey(res.data));
      setExternalPolicyChanged(false);
      void runCLIAction("health");
      resetAuditToFirstPage();
    }
  };

  const handleDecide = async (requestId: string, approve: boolean) => {
    await host.runSnapshotAction(() => aiClient.decide(requestId, approve), { priority: "normal", kind: "normal" });
  };

  // Derived safety & gating states (fail-closed when snapshot missing, stale, or stop pending)
  const fresh = Boolean(snap && !host.stale);
  const stopping = Boolean(host.stopping);
  const actionPending = Boolean(host.busy || stopping);
  const safetyBlockedForControl = Boolean(
    !snap ||
      !snap.safety.globalStopReady ||
      !snap.safety.monitored ||
      !snap.safety.watchdogHealthy ||
      snap.safety.estop ||
      snap.safety.remoteEstop,
  );
  const canStartListening = Boolean(fresh && snap && snap.policy.level !== "off" && !snap.listening && !actionPending);
  const canResume = Boolean(
    fresh &&
      snap &&
      snap.paused &&
      snap.policy.level !== "off" &&
      snap.arbitration !== "physical" &&
      !safetyBlockedForControl &&
      !actionPending,
  );
  const canApplyPolicy = Boolean(
    !actionPending &&
      validationErrors.length === 0 &&
      snap &&
      changeSummary.changed &&
      (!host.stale || changeSummary.isStandardRevoke),
  );
  const canApproveGlobally = Boolean(
    fresh &&
      snap &&
      !snap.paused &&
      snap.arbitration !== "physical" &&
      !safetyBlockedForControl &&
      snap.safety.connected &&
      snap.safety.loopback &&
      !actionPending,
  );

  // Interpolated timers (strictly counting down, clamped to >= 0)
  const leaseRemain = snap?.lease.activeLease != null && snap.lease.leaseSecondsRemaining != null
    ? Math.max(0, snap.lease.leaseSecondsRemaining - elapsedSinceSnapshotSec)
    : null;
  const hardStopRemain = snap?.lease.activeLease != null && snap.lease.hardStopSecondsRemaining != null
    ? Math.max(0, snap.lease.hardStopSecondsRemaining - elapsedSinceSnapshotSec)
    : null;
  const idleRemain = baseIdleRemain !== null
    ? Math.max(0, baseIdleRemain - elapsedSinceSnapshotSec)
    : null;
  const breakerRemain = baseBreakerRemain !== null
    ? Math.max(0, baseBreakerRemain - elapsedSinceSnapshotSec)
    : null;

  const aiEnabling = Boolean(snap && snap.owner !== null && snap.safety.enabled);
  const hasPending = Boolean(snap && snap.pending.length > 0);
  const inputHistoryDesc = useMemo(() => (snap ? [...snap.inputHistory].reverse() : []), [snap]);
  const ntWritesDesc = useMemo(() => (snap ? [...snap.ntWrites].reverse() : []), [snap]);
  const auditRowKeys = useMemo(() => (auditPage ? buildAuditRowKeys(auditPage.records) : []), [auditPage]);
  const auditRowTestIds = useMemo(() => (auditPage ? buildAuditRowTestIds(auditPage.records) : []), [auditPage]);
  const auditNotInitialized = Boolean(
    auditError && auditError.code === "UNAVAILABLE" && auditError.reason === "desktop_unavailable" && !auditPage,
  );

  // Filtered audit rows (current page only; export always anchors to the full displayed page)
  const visibleAuditIndices = useMemo(() => {
    if (!auditPage) return [];
    const indices: number[] = [];
    auditPage.records.forEach((rec, idx) => {
      if (auditDecisionFilter === "all" || rec.decision === auditDecisionFilter) {
        indices.push(idx);
      }
    });
    return indices;
  }, [auditDecisionFilter, auditPage]);

  // Effective disclosure states: default collapsed, auto-open on errors/validation/active export/path defect
  const isGuardrailsExpanded = guardrailsOpen || validationErrors.length > 0;
  const isAuditExpanded = auditOpen || Boolean(auditError && !auditNotInitialized) || Boolean(exportError) || Boolean(exportState);
  const isCliExpanded = cliOpen || Boolean(cliError) || cliStale || Boolean(cliHealth?.pathIssue);

  // Hero headline & tone
  const heroHeadline = !snap
    ? t("AI 异常")
    : aiEnabling
      ? format("AI 控车中 · %@", snap.lease.activeLease ? modeLabel(snap.lease.activeLease.mode) : niModeLabel(snap.safety.mode))
      : hasPending
        ? format("等待人工审批 (%d)", snap.pending.length)
        : snap.paused && snap.policy.level !== "off"
          ? t("AI 已暂停")
          : snap.listening
            ? t("监听中")
            : snap.policy.level !== "off"
              ? t("待启动监听")
              : t("AI 已关闭");

  const heroDotClass = !snap
    ? "tone-danger"
    : aiEnabling
      ? "tone-danger"
      : hasPending || (snap.paused && snap.policy.level !== "off")
        ? "tone-warning"
        : snap.listening
          ? "tone-success"
          : snap.policy.level !== "off"
            ? "tone-accent"
            : "tone-neutral";

  const guardrailsSummary = draft.level === "off"
    ? t("已关闭所有 AI 接口")
    : draft.level === "readOnly"
      ? format("仅只读 · 空闲 %@", formatDurationSeconds(draft.guardrails.idleRevokeSeconds))
      : format(
          "最长 %@ · 限幅 %d%% · 空闲 %@",
          formatDurationSeconds(draft.guardrails.maxEnableDurationSeconds),
          Math.round(draft.guardrails.maxStickMagnitude * 100),
          formatDurationSeconds(draft.guardrails.idleRevokeSeconds),
        );

  const auditSummary = auditNotInitialized
    ? t("尚未生成")
    : auditError
      ? t("读取失败")
      : format("第 %d 页 · %d 条", auditCursorStack.length, auditPage?.records.length ?? 0);

  const estopOK = Boolean(snap && !snap.safety.estop && !snap.safety.remoteEstop);
  const estopFloorText = !snap
    ? t("快照未就绪")
    : snap.safety.estop && snap.safety.remoteEstop
      ? t("本地 + 远端急停")
      : snap.safety.estop
        ? t("本地急停")
        : snap.safety.remoteEstop
          ? t("远端急停")
          : t("无急停");
  const targetFloorOK = Boolean(snap && snap.safety.monitored && snap.safety.connected && snap.safety.loopback);
  const targetFloorNeutral = Boolean(snap && snap.safety.monitored && !snap.safety.connected);
  const targetFloorText = !snap
    ? t("快照未就绪")
    : !snap.safety.monitored
      ? t("监控不可用")
      : snap.safety.connected && snap.safety.loopback
        ? "127.0.0.1"
        : t("非回环或未连接");

  return (
    <div className="ai-page" data-testid="ai-control-page">
      {/* 1. Exception & critical alerts (only shown when active) */}
      {host.loadError && !snap ? (
        <div className="ai-banner tone-danger" data-testid="ai-load-error">
          <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("无法读取 AI 桌面宿主状态")}</span>
            <span className="ai-banner-text">
              <span className="mono">[{host.loadError.code}]</span> {errorReasonMessage(host.loadError.reason, host.loadError.code)}
            </span>
          </div>
          <div className="ai-banner-actions">
            <button type="button" className="btn" data-testid="ai-refresh" disabled={stopping} onClick={() => { void host.refresh(); }}>
              <Symbol name="arrow.clockwise" size={12} weight="medium" />
              {t("重试加载")}
            </button>
          </div>
        </div>
      ) : null}

      {stopping ? (
        <div className="ai-banner tone-warning" data-testid="ai-stopping-banner">
          <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("正在执行停机操作")}</span>
            <span className="ai-banner-text">
              {t("正在等待宿主确认暂停或紧急切断；确认前已阻止冲突的普通控制与审批操作，您仍可随时再次点击「紧急切断 AI」。")}
            </span>
          </div>
        </div>
      ) : null}

      {host.stale ? (
        <div className="ai-banner tone-warning" data-testid="ai-stale-banner">
          <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("AI 监控快照已过期")}</span>
            <span className="ai-banner-text">
              {format(
                "快照超过 %d 秒未刷新（或连续刷新失败）。在恢复最新数据前，已禁止放宽权限、启动监听、恢复控制与批准操作；您仍可随时暂停或紧急切断。",
                Math.max(4, host.staleSeconds),
              )}
            </span>
          </div>
          <div className="ai-banner-actions">
            <button type="button" className="btn" data-testid="ai-refresh-stale" disabled={stopping} onClick={() => { void host.refresh(); }}>
              <Symbol name="arrow.clockwise" size={12} weight="medium" />
              {t("立即刷新")}
            </button>
          </div>
        </div>
      ) : null}

      {host.actionError ? (() => {
        const err = host.actionError;
        const missingSuffix = err.missing ? ` (${escapeUntrustedText(err.missing, 64).text})` : "";
        const rawDetail = `${errorReasonMessage(err.reason, err.code)}${missingSuffix}`;
        const compactDetail = rawDetail.replace(/[。.]$/, "");
        const title = err.action === "cutoff"
          ? t("紧急切断失败")
          : err.action === "pause"
            ? t("暂停 AI 失败")
            : t("操作被拒绝");
        const body = err.action === "cutoff"
          ? format(
              "紧急切断请求未获宿主确认（%@）。请勿假定 AI 已切断，请重试「紧急切断 AI」或使用全局急停键。",
              compactDetail,
            )
          : err.action === "pause"
            ? format(
                "暂停 AI 请求未获宿主确认（%@）。请勿假定 AI 已暂停，请重试「暂停 AI」或直接点击「紧急切断 AI」。",
                compactDetail,
              )
            : rawDetail;
        return (
          <div className="ai-banner tone-danger" data-testid="ai-action-error">
            <span className="ai-banner-icon"><Symbol name="exclamationmark.octagon.fill" size={14} weight="semibold" /></span>
            <div className="ai-banner-body">
              <span className="ai-banner-title">
                {title} · {errorCodeLabel(err.code)}
              </span>
              <span className="ai-banner-text">{body}</span>
            </div>
            <div className="ai-banner-actions">
              <button type="button" className="btn" data-testid="ai-dismiss-error" onClick={host.clearActionError}>
                {t("忽略")}
              </button>
            </div>
          </div>
        );
      })() : null}

      {snap && breakerRemain !== null && breakerRemain > 0 ? (
        <div className="ai-banner tone-warning" data-testid="ai-breaker-banner">
          <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("重试风暴熔断冷却中")}</span>
            <span className="ai-banner-text">
              {format(
                "短时间连续触发拒绝（窗口内 %d 次），当前冷却剩余 %@ 秒。期间控制请求将被自动拦截。",
                snap.lease.breakerRejectionsInWindow,
                breakerRemain.toFixed(1),
              )}
            </span>
          </div>
        </div>
      ) : null}

      {snap && snap.lease.idleDowngraded ? (
        <div className="ai-banner tone-warning" data-testid="ai-idle-downgrade-banner">
          <span className="ai-banner-icon"><Symbol name="timer" size={14} /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("已触发空闲自动撤权")}</span>
            <span className="ai-banner-text">
              {format(
                "配置档位为「%@」，但因长时间空闲已自动降级为「%@」。如需恢复，请在失能空闲状态下重新应用策略。",
                levelLabel(snap.lease.configuredLevel),
                levelLabel(snap.lease.effectiveLevel),
              )}
            </span>
          </div>
        </div>
      ) : null}

      {snap && snap.policy.level !== "off" && !snap.listening ? (
        <div className="ai-banner tone-info" data-testid="ai-not-listening-banner">
          <span className="ai-banner-icon"><Symbol name="info.circle" size={12} /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{format("已配置为「%@」，但本机监听尚未启动", levelLabel(snap.policy.level))}</span>
            <span className="ai-banner-text">
              {t("配置已就绪，点击「启动本机监听」接入 CLI。")}
            </span>
          </div>
        </div>
      ) : null}

      {snap && (snap.policy.level === "simOnly" || snap.policy.level === "askBeforeAct") && (!snap.safety.connected || !snap.safety.loopback) ? (
        <div className="ai-banner tone-warning" data-testid="ai-loopback-warning">
          <span className="ai-banner-icon"><Symbol name="network" size={11} weight="medium" /></span>
          <div className="ai-banner-body">
            <span className="ai-banner-title">{t("当前连接不满足仿真 AI 控制条件")}</span>
            <span className="ai-banner-text">
              {t("Phase 3 桌面 AI 控制仅允许 NI 协议并显式连接 127.0.0.1 本机回环仿真器（且不能依赖自动发现、主机别名或探针豁免）。")}
            </span>
          </div>
        </div>
      ) : null}

      {/* 2. Compact Hero Control Card + Integrated 1-Row Physical Safety Floor */}
      <section
        className={`ai-hero-card${aiEnabling ? " is-live" : hasPending ? " has-pending" : ""}`}
        data-testid="ai-hero-card"
      >
        <div className="ai-hero-main">
          <div className="ai-hero-top">
            <div className="ai-hero-left">
              <div className="ai-hero-title-row">
                <span className={`ai-status-dot ${heroDotClass}`} aria-hidden="true" />
                <span className="ai-hero-headline">{heroHeadline}</span>
                <span className="badge ai-badge-accent" data-testid="ai-current-level">
                  {snap ? levelLabel(snap.policy.level) : "—"}
                </span>
                {snap && snap.lease.idleDowngraded ? (
                  <StatusBadge tone="warning" symbol="timer">{levelLabel(snap.lease.effectiveLevel)}</StatusBadge>
                ) : null}
              </div>

              <div className="ai-hero-facts">
                <span className="ai-fact-item" data-testid="ai-listening-state">
                  <StatusBadge tone={snap?.listening ? "success" : "neutral"} symbol={snap?.listening ? "checkmark.circle.fill" : "info.circle"}>
                    {snap ? (snap.listening ? t("监听中") : t("未监听")) : "—"}
                  </StatusBadge>
                </span>
                <span className="ai-fact-sep" aria-hidden="true">·</span>
                <span className="ai-fact-item">
                  <Symbol name="terminal" size={12} weight="medium" />
                  <span className="tabular" data-testid="ai-session-count">{snap ? format("会话 %d/4", snap.sessions.length) : "—"}</span>
                </span>
                <span className="ai-fact-sep" aria-hidden="true">·</span>
                <span className="ai-fact-item" data-testid="ai-control-state">
                  {snap ? (
                    aiEnabling ? (
                      <StatusBadge tone="danger" symbol="cpu">{t("AI 使能中")}</StatusBadge>
                    ) : snap.paused ? (
                      <StatusBadge tone="warning" symbol="pause">{t("已暂停")}</StatusBadge>
                    ) : (
                      <span className="ai-muted">{t("未使能")}</span>
                    )
                  ) : "—"}
                </span>
                <span className="ai-fact-sep" aria-hidden="true">·</span>
                <span className="ai-fact-item">
                  <Symbol name="network" size={11} weight="medium" />
                  <span className="mono" data-testid="ai-target-peer">
                    {snap?.target ? escapeUntrustedText(snap.target, 64).text : t("未连接", "ai.target")}
                  </span>
                </span>
              </div>
            </div>

            <div className="ai-hero-actions">
              {snap && !snap.listening ? (
                <button
                  type="button"
                  className="btn tinted"
                  data-testid="ai-listen"
                  disabled={!canStartListening}
                  title={
                    snap.policy.level === "off"
                      ? t("请先选择高于「关闭」的权限档位并应用策略，再启动本机监听。")
                      : t("启动受保护的本机 IPC 监听器，允许本机 CLI 握手接入。")
                  }
                  onClick={() => { void handleListen(); }}
                >
                  <Symbol name="play.fill" size={12} weight="medium" />
                  {t("启动本机监听")}
                </button>
              ) : null}

              {snap?.paused ? (
                <button
                  type="button"
                  className="btn tinted"
                  data-testid="ai-resume"
                  disabled={!canResume}
                  title={t("在失能、空闲且安全门就绪后，恢复被暂停的 AI 控制。")}
                  onClick={() => { void handleResume(); }}
                >
                  <Symbol name="play.circle" size={12} weight="medium" />
                  {t("恢复 AI")}
                </button>
              ) : null}

              <button
                type="button"
                className="btn warning-outline"
                data-testid="ai-pause"
                disabled={false}
                title={t("立即失能并冻结后续 AI 控制，保留当前策略与只读会话。")}
                onClick={() => { void handlePause(); }}
              >
                <Symbol name="pause" size={12} weight="medium" />
                {t("暂停 AI")}
              </button>

              <button
                type="button"
                className="btn tinted danger"
                data-testid="ai-cutoff"
                disabled={false}
                title={t("立即失能、清零虚拟输入、断开全部 CLI 会话、关闭监听并重置为「关闭」。不会复位急停锁存。")}
                onClick={() => { void handleCutoff(); }}
              >
                <Symbol name="power" size={12} weight="medium" />
                {t("紧急切断 AI")}
              </button>
            </div>
          </div>

          {/* Live Lease / Idle / Breaker Countdown Strip */}
          {snap && (snap.lease.activeLease || idleRemain !== null || (breakerRemain !== null && breakerRemain > 0)) ? (
            <div className="ai-timers" data-testid="ai-lease-timers">
              {snap.lease.activeLease ? (
                <>
                  <div className="ai-timer-card" data-testid="ai-lease-renewal-card">
                    <div className="ai-timer-head">
                      <span className="w-semibold">{t("续约倒计时")}</span>
                      <span className="mono tabular">
                        {leaseRemain !== null
                          ? (leaseRemain <= 0 ? t("已到期") : format("剩余 %@", formatDurationSeconds(leaseRemain)))
                          : "—"}
                      </span>
                    </div>
                    <div className="ai-bar-track">
                      <div
                        className={`ai-bar-fill${leaseRemain !== null && leaseRemain <= 0.4 ? " tone-danger" : " tone-warning"}`}
                        style={{
                          width: `${Math.max(0, Math.min(100, ((leaseRemain ?? 0) / Math.max(0.05, snap.policy.guardrails.leaseIntervalSeconds)) * 100))}%`,
                        }}
                      />
                    </div>
                    <span className="caption secondary">
                      {format("活跃租约 #%d · %@ · %@", snap.lease.activeLease.id, modeLabel(snap.lease.activeLease.mode), escapeUntrustedText(snap.lease.activeLease.target, 64).text)}
                    </span>
                  </div>

                  <div className="ai-timer-card" data-testid="ai-lease-hardstop-card">
                    <div className="ai-timer-head">
                      <span className="w-semibold">{t("硬停上限")}</span>
                      <span className="mono tabular">
                        {hardStopRemain !== null
                          ? (hardStopRemain <= 0 ? t("已到期") : format("剩余 %@", formatDurationSeconds(hardStopRemain)))
                          : "—"}
                      </span>
                    </div>
                    <div className="ai-bar-track">
                      <div
                        className={`ai-bar-fill${hardStopRemain !== null && hardStopRemain <= 2 ? " tone-danger" : ""}`}
                        style={{
                          width: `${Math.max(0, Math.min(100, ((hardStopRemain ?? 0) / Math.max(1, snap.lease.activeLease.requestedDuration)) * 100))}%`,
                        }}
                      />
                    </div>
                    <span className="caption secondary">
                      {t("租约持有人")}: <span className="mono">{snap.owner ?? t("无")}</span>
                    </span>
                  </div>
                </>
              ) : null}

              {idleRemain !== null ? (
                <div className="ai-timer-card" data-testid="ai-idle-timer-card">
                  <div className="ai-timer-head">
                    <span className="w-semibold">{t("空闲自动撤权")}</span>
                    <span className="mono tabular">{format("剩余 %@", formatDurationSeconds(idleRemain))}</span>
                  </div>
                  <div className="ai-bar-track">
                    <div
                      className="ai-bar-fill tone-success"
                      style={{
                        width: `${Math.max(0, Math.min(100, (idleRemain / Math.max(1, snap.policy.guardrails.idleRevokeSeconds)) * 100))}%`,
                      }}
                    />
                  </div>
                </div>
              ) : null}

              {breakerRemain !== null && breakerRemain > 0 ? (
                <div className="ai-timer-card" data-testid="ai-breaker-timer-card">
                  <div className="ai-timer-head">
                    <span className="w-semibold">{t("熔断冷却倒计时")}</span>
                    <span className="mono tabular">{format("剩余 %@", formatDurationSeconds(breakerRemain))}</span>
                  </div>
                  <div className="ai-bar-track">
                    <div
                      className="ai-bar-fill tone-danger"
                      style={{ width: `${Math.max(0, Math.min(100, (breakerRemain / 30) * 100))}%` }}
                    />
                  </div>
                </div>
              ) : null}
            </div>
          ) : (
            <div className="ai-idle-strip" data-testid="ai-no-active-lease">
              <span className="with-symbol secondary">
                <Symbol name="timer" size={11} weight="medium" />
                <span>{t("当前无活跃控制租约")}</span>
              </span>
              {snap?.policy.level === "off" ? (
                <span className="ai-idle-hint">{t("选择权限档位并应用后即可启动监听。")}</span>
              ) : null}
              <span className="ai-grow" />
              <span className="caption secondary" data-testid="ai-last-stop">
                {snap?.lastStop ? `${t("最近停机")}: ${stopReasonLabel(snap.lastStop)}` : `${t("最近停机")}: ${t("无")}`}
              </span>
            </div>
          )}
        </div>

        {/* Integrated Compact 1-Row Physical Safety Floor */}
        <div className="ai-safety-strip" data-testid="ai-safety-floor" title={t("不可关闭；AI 无法修改策略或复位急停。")}>
          <span className="ai-safety-strip-label">
            <Symbol name="lock.fill" size={12} />
            <span>{t("物理安全底线")}</span>
          </span>

          <span className={`ai-safety-pill${snap ? (snap.safety.globalStopReady ? " ok" : " fail") : ""}`}>
            <Symbol
              name={snap?.safety.globalStopReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"}
              size={11}
              weight="medium"
            />
            <span className="ai-safety-pill-k">{t("急停监听")}</span>
            <span className="ai-safety-pill-v">
              {snap ? (snap.safety.globalStopReady ? t("已就绪") : t("未就绪")) : t("快照未就绪")}
            </span>
          </span>

          <span className={`ai-safety-pill${snap ? (snap.safety.watchdogHealthy ? " ok" : " fail") : ""}`}>
            <Symbol
              name={snap?.safety.watchdogHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"}
              size={11}
              weight="medium"
            />
            <span className="ai-safety-pill-k">{t("看门狗")}</span>
            <span className="ai-safety-pill-v">
              {snap ? (snap.safety.watchdogHealthy ? t("正常") : t("异常冻结")) : t("快照未就绪")}
            </span>
          </span>

          <span className={`ai-safety-pill${snap ? (estopOK ? " ok" : " fail") : ""}`}>
            <Symbol
              name={estopOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"}
              size={11}
              weight="medium"
            />
            <span className="ai-safety-pill-k">{t("急停")}</span>
            <span className="ai-safety-pill-v">{estopFloorText}</span>
          </span>

          <span className={`ai-safety-pill${snap ? (targetFloorOK ? " ok" : targetFloorNeutral ? " neutral" : " fail") : ""}`}>
            <Symbol
              name={targetFloorOK ? "checkmark.circle.fill" : targetFloorNeutral ? "network" : "exclamationmark.triangle.fill"}
              size={11}
              weight="medium"
            />
            <span className="ai-safety-pill-k">{t("回环与监控")}</span>
            <span className="ai-safety-pill-v">{targetFloorText}</span>
          </span>

          {onNavigate && snap && !snap.safety.globalStopReady ? (
            <button type="button" className="btn ai-safety-perm-btn" data-testid="ai-open-permissions" onClick={() => onNavigate("permissions")}>
              {t("前往权限与帮助")}
            </button>
          ) : null}
        </div>
      </section>

      {/* 3. Priority Human Approval Queue (Promoted right below Hero ONLY when pending > 0) */}
      {hasPending && snap ? (
        <Panel
          title={t("人工审批队列")}
          className="ai-approval-panel has-items"
          trailing={
            <StatusBadge tone="warning" symbol="exclamationmark.triangle.fill" testId="ai-pending-count">
              {format("AI 待审批 · %d", snap.pending.length)}
            </StatusBadge>
          }
        >
          <div className="ai-approval-list" data-testid="ai-approval-list">
            {snap.pending.map((item, index) => {
              const remaining = Math.max(0, item.secondsRemaining - elapsedSinceSnapshotSec);
              const expired = remaining <= 0;
              const paramsView = inspectApprovalParams(item);
              const unverifiableMsg = paramsView.unverifiableReason
                ? approvalIntegrityMessage(paramsView.unverifiableReason)
                : undefined;
              const approveDisabled = expired || !canApproveGlobally || !paramsView.verifiable;
              const approveTooltip = !paramsView.verifiable
                ? unverifiableMsg
                : expired || host.stale
                  ? t("该审批已过期或快照已过期，无法批准。")
                  : stopping
                    ? t("正在执行暂停或紧急切断，已阻止批准操作。")
                    : !canApproveGlobally
                      ? t("当前处于暂停、实体手柄接管或安全门未就绪状态，无法批准。")
                      : undefined;
              const isExpanded = Boolean(expandedApprovals[item.id]);
              const showFullBinding = Boolean(fullBindingApprovals[item.id] && paramsView.formattedRequest);
              const activeText = showFullBinding && paramsView.formattedRequest
                ? paramsView.formattedRequest
                : paramsView.formattedParams;
              const copySource = showFullBinding && paramsView.rawRequestText
                ? paramsView.rawRequestText
                : paramsView.rawParamsText;

              return (
                <article
                  key={item.id}
                  className={`ai-approval-card${expired ? " is-expired" : ""}`}
                  data-testid={`ai-approval-card-${index}`}
                  data-request-id={item.id}
                >
                  <div className="ai-approval-head">
                    <span className="w-semibold mono">{escapeUntrustedText(item.request.method, 64).text}</span>
                    <StatusBadge tone="warning" symbol="exclamationmark.triangle.fill">
                      {t("不可信请求参数")}
                    </StatusBadge>
                    {paramsView.hasLargeInt ? (
                      <StatusBadge tone="accent" symbol="info.circle" testId={`ai-approval-bigint-${index}`}>
                        {t("大整数精确保留")}
                      </StatusBadge>
                    ) : null}
                    <span className="ai-grow" />
                    {expired ? (
                      <StatusBadge tone="danger" symbol="xmark.circle">{t("审批已过期")}</StatusBadge>
                    ) : (
                      <span className="badge tone-neutral mono tabular">
                        {format("剩余 %@", formatDurationSeconds(remaining))}
                      </span>
                    )}
                  </div>

                  <div className="ai-bar-track">
                    <div
                      className={`ai-bar-fill${remaining <= 5 ? " tone-danger" : " tone-warning"}`}
                      style={{ width: `${Math.max(0, Math.min(100, (remaining / AI_APPROVAL_TTL_SECONDS) * 100))}%` }}
                    />
                  </div>

                  <div className="ai-approval-meta">
                    <span>{t("会话")}: <span className="mono">{escapeUntrustedText(item.request.session, 64).text}</span></span>
                    <span>{t("目标")}: <span className="mono">{escapeUntrustedText(item.request.target, 64).text}</span></span>
                    <span>{t("租约")}: <span className="mono">{item.request.leaseId != null ? `#${item.request.leaseId}` : t("无")}</span></span>
                  </div>

                  {!paramsView.verifiable && unverifiableMsg ? (
                    <div className="ai-banner tone-danger" data-testid={`ai-approval-unverifiable-${index}`}>
                      <span className="ai-banner-icon"><Symbol name="exclamationmark.octagon.fill" size={14} weight="semibold" /></span>
                      <div className="ai-banner-body">
                        <span className="ai-banner-title">{t("无法核对完整参数，已禁止批准")}</span>
                        <span className="ai-banner-text">{unverifiableMsg}</span>
                      </div>
                    </div>
                  ) : null}

                  <div>
                    <div className="ai-approval-params-head">
                      <span className="caption secondary">
                        {showFullBinding ? t("完整绑定请求") : t("原始参数（精确无损）")}
                      </span>
                      <span className="caption secondary mono tabular" data-testid={`ai-approval-size-${index}`}>
                        {format("%d 字节 · %d 字符", paramsView.byteLength, paramsView.charLength)}
                      </span>
                      <span className="ai-grow" />
                      {paramsView.formattedRequest ? (
                        <button
                          type="button"
                          className="btn"
                          data-testid={`ai-approval-toggle-binding-${index}`}
                          onClick={() => setFullBindingApprovals((prev) => ({ ...prev, [item.id]: !prev[item.id] }))}
                        >
                          {showFullBinding ? t("仅看参数") : t("完整绑定请求")}
                        </button>
                      ) : null}
                      {paramsView.isLong ? (
                        <button
                          type="button"
                          className="btn"
                          data-testid={`ai-approval-expand-${index}`}
                          onClick={() => setExpandedApprovals((prev) => ({ ...prev, [item.id]: !prev[item.id] }))}
                        >
                          {isExpanded ? t("收起高度") : t("展开全部")}
                        </button>
                      ) : null}
                      <button
                        type="button"
                        className="btn"
                        data-testid={`ai-approval-copy-${index}`}
                        onClick={() => {
                          void navigator.clipboard?.writeText(copySource).then(
                            () => { if (mountedRef.current) setCopiedApprovalId(item.id); },
                            () => undefined,
                          );
                        }}
                      >
                        <Symbol name="doc.on.doc" size={12} weight="medium" />
                        {copiedApprovalId === item.id ? t("已复制") : t("复制原文")}
                      </button>
                    </div>
                    <pre
                      className={`ai-pre ai-pre-approval${isExpanded ? " is-expanded" : ""}`}
                      data-testid={`ai-approval-params-${index}`}
                    >
                      {activeText}
                    </pre>
                  </div>

                  <div className="ai-approval-actions">
                    <button
                      type="button"
                      className="btn tinted success"
                      data-testid={`ai-approve-${index}`}
                      disabled={approveDisabled}
                      title={approveTooltip}
                      onClick={() => { void handleDecide(item.id, true); }}
                    >
                      <Symbol name="checkmark.circle" size={12} weight="medium" />
                      {t("批准一次")}
                    </button>
                    <button
                      type="button"
                      className="btn"
                      data-testid={`ai-reject-${index}`}
                      disabled={actionPending}
                      onClick={() => { void handleDecide(item.id, false); }}
                    >
                      <Symbol name="xmark.circle" size={12} weight="medium" />
                      {t("拒绝", "ai.approval.action")}
                    </button>
                    <span className="ai-grow" />
                    <button
                      type="button"
                      className="btn tinted danger"
                      data-testid={`ai-approval-cutoff-${index}`}
                      disabled={false}
                      onClick={() => { void handleCutoff(); }}
                    >
                      <Symbol name="power" size={12} weight="medium" />
                      {t("紧急切断")}
                    </button>
                  </div>
                </article>
              );
            })}
          </div>
        </Panel>
      ) : null}

      {/* 4. Unified Live Activity & Results (Sessions + Arbitration + Virtual Input + NT4 Writes) */}
      <Panel
        title={t("运行状态与结果")}
        className="ai-activity-panel"
        trailing={
          <div className="ai-activity-badges">
            <span className="ai-inline-kv">
              <span className="ai-muted">{t("驾驶模式")}</span>
              <span className="w-semibold">{snap ? niModeLabel(snap.safety.mode) : "—"}</span>
            </span>
            <span className="ai-fact-sep" aria-hidden="true">·</span>
            <span className="ai-inline-kv">
              <span className="ai-muted">{t("最近指令")}</span>
              <span className="w-semibold mono">
                {snap?.lastCommand ? escapeUntrustedText(snap.lastCommand, 48).text : t("无")}
              </span>
            </span>
          </div>
        }
      >
        <div className="ai-runtime-bar" data-testid="ai-activity-section">
          <div
            className={`ai-arb-pill${snap?.arbitration === "physical" ? " tone-warning" : snap?.arbitration === "virtual" ? " tone-danger" : ""}`}
            data-testid="ai-arbitration-card"
          >
            <Symbol name="gamecontroller" size={14} />
            <span className="w-semibold" data-testid="ai-arbitration-state">
              {snap?.arbitration === "physical"
                ? t("实体手柄接管中（人工优先）")
                : snap?.arbitration === "virtual"
                  ? t("AI 虚拟输入生效中")
                  : t("中性 / 无活跃输入")}
            </span>
          </div>

          {snap && snap.sessions.length > 0 ? (
            <div className="ai-session-chips" data-testid="ai-session-list">
              {snap.sessions.map((session) => {
                const client = formatUntrustedEnvelope(session.client, 96);
                const isOwner = snap.owner === session.id;
                return (
                  <div key={session.id} className="ai-session-chip" data-testid={`ai-session-${session.id}`}>
                    <span className="mono w-semibold">{escapeUntrustedText(session.id, 32).text}</span>
                    <span className="ai-untrusted-inline">{client.text || "—"}</span>
                    {client.truncated ? (
                      <StatusBadge tone="warning">{format("已截断 · 原始 %d B", client.originalByteCount)}</StatusBadge>
                    ) : null}
                    <StatusBadge tone={isOwner ? "danger" : "neutral"}>
                      {isOwner ? t("当前持有人") : t("只读 / 空闲")}
                    </StatusBadge>
                  </div>
                );
              })}
            </div>
          ) : (
            <span className="caption secondary">{t("无已认证会话")}</span>
          )}
        </div>

        {snap?.arbitration === "physical" ? (
          <div className="ai-banner tone-warning">
            <span className="ai-banner-icon"><Symbol name="gamecontroller" size={14} /></span>
            <div className="ai-banner-body">
              <span className="ai-banner-text">
                {t("检测到实体手柄输入，所有 AI 虚拟输入已立即归零并中断。解除实体输入后不会自动恢复原租约。")}
              </span>
            </div>
          </div>
        ) : null}

        {snap && !snap.virtualInput.neutral && snap.virtualInput.activeSlots.length > 0 ? (
          <div className="ai-slot-strip" data-testid="ai-active-slots">
            {snap.virtualInput.activeSlots.map((slot) => {
              const formatted = formatSlotSample(slot);
              return (
                <div key={slot.slot} className="ai-slot-chip">
                  <span className="w-semibold">{format("槽位 %d", slot.slot)}</span>
                  <span className="ai-cell-mono">{t("轴")}: {formatted.axesText}</span>
                  <span className="ai-cell-mono">{t("按键")}: {formatted.buttonsText} · {t("POV")}: {formatted.povsText}</span>
                </div>
              );
            })}
          </div>
        ) : null}

        {inputHistoryDesc.length === 0 && ntWritesDesc.length === 0 ? (
          <div className="ai-quiet-empty" data-testid="ai-input-history-empty">
            <span className="caption secondary">{t("暂无虚拟输入与 NT4 写入")}</span>
          </div>
        ) : (
          <div className="ai-results-stack">
            {inputHistoryDesc.length > 0 ? (
              <div className="ai-subblock">
                <div className="ai-subblock-head">
                  <span className="fs12 w-semibold">{t("虚拟输入")}</span>
                  <StatusBadge tone="accent">{String(inputHistoryDesc.length)}</StatusBadge>
                </div>
                <div className="ai-table-wrap ai-table-scroll" data-testid="ai-input-history-table">
                  <table className="ai-table">
                    <thead>
                      <tr>
                        <th>{t("编号 / 槽位")}</th>
                        <th>{t("AI 原始值")}</th>
                        <th>{t("服务端限幅值")}</th>
                        <th>{t("实际发送值（NI 解码）")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {inputHistoryDesc.map((entry) => {
                        const req = formatSlotSample(entry.requested);
                        const app = formatSlotSample(entry.applied);
                        const sent = entry.sent ? formatSlotSample(entry.sent) : null;
                        const clamped = sampleWasClamped(entry.requested, entry.applied);
                        return (
                          <tr key={entry.id} data-testid={`ai-input-row-${entry.id}`}>
                            <td>
                              <div className="ai-cell-stack">
                                <span className="ai-cell-mono w-semibold">#{entry.id} · {format("槽位 %d", entry.slot)}</span>
                                <span className="caption secondary mono">{escapeUntrustedText(entry.session, 32).text}</span>
                                {clamped ? <StatusBadge tone="warning">{t("已限幅")}</StatusBadge> : null}
                              </div>
                            </td>
                            <td>
                              <div className="ai-cell-stack ai-cell-mono">
                                <span>{t("轴")}: {req.axesText}</span>
                                <span>{t("按键")}: {req.buttonsText} · {t("POV")}: {req.povsText}</span>
                              </div>
                            </td>
                            <td>
                              <div className={`ai-cell-stack ai-cell-mono${clamped ? " ai-cell-clamped" : ""}`}>
                                <span>{t("轴")}: {app.axesText}</span>
                                <span>{t("按键")}: {app.buttonsText} · {t("POV")}: {app.povsText}</span>
                              </div>
                            </td>
                            <td>
                              {sent ? (
                                <div className="ai-cell-stack ai-cell-mono">
                                  <span>{t("轴")}: {sent.axesText}</span>
                                  <span>{t("按键")}: {sent.buttonsText} · {t("POV")}: {sent.povsText}</span>
                                </div>
                              ) : (
                                <StatusBadge tone="neutral">{t("未观测到发送")}</StatusBadge>
                              )}
                            </td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              </div>
            ) : null}

            {ntWritesDesc.length > 0 ? (
              <div className="ai-subblock">
                <div className="ai-subblock-head">
                  <span className="fs12 w-semibold">{t("NT4 写入")}</span>
                  <StatusBadge tone="accent">{String(ntWritesDesc.length)}</StatusBadge>
                </div>
                <div className="ai-table-wrap ai-table-scroll" data-testid="ai-nt-writes-table">
                  <table className="ai-table">
                    <thead>
                      <tr>
                        <th>{t("主题（不可信）")}</th>
                        <th>{t("会话")}</th>
                        <th>{t("写入前")}</th>
                        <th>{t("写入后（已发送）")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {ntWritesDesc.map((entry, idx) => {
                        const topic = formatUntrustedEnvelope(entry.topic, 160);
                        const beforeVal = formatNT4Value(entry.before);
                        const afterVal = formatNT4Value(entry.after);
                        return (
                          <tr key={`${entry.session}-${idx}-${topic.text}`} data-testid={`ai-nt-write-row-${idx}`}>
                            <td>
                              <div className="ai-cell-stack">
                                <span className="ai-cell-mono">{topic.text}</span>
                                {topic.truncated ? (
                                  <StatusBadge tone="warning">{format("已截断 · 原始 %d B", topic.originalByteCount)}</StatusBadge>
                                ) : null}
                              </div>
                            </td>
                            <td className="ai-cell-mono">{escapeUntrustedText(entry.session, 32).text}</td>
                            <td className="ai-cell-mono">{beforeVal.text}</td>
                            <td className="ai-cell-mono">{afterVal.text}</td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              </div>
            ) : null}
          </div>
        )}
      </Panel>

      {/* 5. Compact Permissions Bar + Collapsible Guardrails */}
      <Panel title={t("权限配置")}>
        <div className="ai-level-strip" role="group" aria-label={t("权限档位")}>
          {AI_LEVELS.map((level) => {
            const allowed = AI_PHASE3_ENABLED_LEVELS.has(level);
            const selected = draft.level === level;
            const active = snap?.policy.level === level;
            return (
              <button
                key={level}
                type="button"
                className="ai-level-pill"
                data-testid={`ai-level-${level}`}
                aria-pressed={selected}
                disabled={!allowed || actionPending}
                title={levelDescription(level)}
                onClick={() => selectLevel(level)}
              >
                {active && allowed ? <span className="ai-level-active-dot" aria-hidden="true" /> : null}
                <span className="ai-level-pill-title">{levelLabel(level)}</span>
                {!allowed ? <Symbol name="lock.fill" size={12} /> : null}
              </button>
            );
          })}
        </div>

        <span className="caption secondary">{levelDescription(draft.level)}</span>

        {validationErrors.length > 0 ? (
          <div className="ai-validation-list" data-testid="ai-policy-validation-errors">
            {validationErrors.map((msg) => <span key={msg}>{msg}</span>)}
          </div>
        ) : null}

        <div className="ai-policy-footer">
          <div className="callout secondary">
            {externalPolicyChanged ? (
              <span className="warning-text">{t("生效策略已变更，可点击「还原」同步最新值。")}</span>
            ) : !changeSummary.changed ? (
              <span>{t("未修改")}</span>
            ) : changeSummary.isRelaxation ? (
              <span className="warning-text">{t("将放宽权限（需失能、无实体输入且安全门就绪）")}</span>
            ) : (
              <span>{t("将收紧权限（立即生效；若使能中将先同步失能）")}</span>
            )}
          </div>
          <span className="ai-grow" />
          <button
            type="button"
            className="btn"
            data-testid="ai-reset-preset"
            disabled={actionPending}
            onClick={handleResetToPreset}
          >
            {t("恢复档位默认")}
          </button>
          <button
            type="button"
            className="btn"
            data-testid="ai-revert-policy"
            disabled={!dirty || !snap || actionPending}
            onClick={handleRevertDraft}
          >
            <Symbol name="arrow.uturn.backward" size={12} weight="medium" />
            {t("还原")}
          </button>
          <button
            type="button"
            className="btn tinted"
            data-testid="ai-apply-policy"
            disabled={!canApplyPolicy}
            onClick={() => { void handleApplyPolicy(); }}
          >
            {host.busy ? t("正在提交…") : t("应用权限策略")}
          </button>
        </div>

        <div className="panel-divider" />

        {/* Collapsible Guardrails Editor */}
        <details className="ai-disclosure-inline" open={isGuardrailsExpanded} data-testid="ai-disclosure-guardrails">
          <summary
            className="ai-disclosure-summary"
            data-testid="ai-toggle-guardrails"
            onClick={(e) => {
              e.preventDefault();
              setGuardrailsOpen((prev) => !prev);
            }}
          >
            <span className="ai-disclosure-chevron">
              {isGuardrailsExpanded
                ? <Symbol name="chevron.down" size={9} weight="semibold" />
                : <Symbol name="chevron.right" size={10} weight="semibold" />}
            </span>
            <span className="fs12 w-semibold">{t("详细安全护栏")}</span>
            <span className="caption secondary mono ai-disclosure-meta">{guardrailsSummary}</span>
          </summary>

          <div className="ai-disclosure-body">
            <div className="ai-guardrail-grid">
              <div className="ai-guardrail-box">
                <div className="ai-toggle-row">
                  <span className="ai-toggle-title">
                    {t("允许控制真机")}
                    <StatusBadge tone="danger" symbol="lock.shield">{t("本阶段禁止真机")}</StatusBadge>
                  </span>
                  <ToggleSwitch
                    checked={false}
                    disabled
                    label={t("允许控制真机")}
                    testId="ai-guard-allow-real-robot"
                    onChange={() => undefined}
                  />
                </div>
              </div>

              <div className="ai-guardrail-box">
                <div className="ai-toggle-row">
                  <span className="ai-toggle-title">{t("每次使能前二次人工确认")}</span>
                  <ToggleSwitch
                    checked={draft.guardrails.requirePerEnableApproval}
                    disabled={draft.level === "off" || actionPending}
                    label={t("每次使能前二次人工确认")}
                    testId="ai-guard-require-approval"
                    onChange={(next) => updateGuardrail("requirePerEnableApproval", next)}
                  />
                </div>
              </div>

              <div className="ai-guardrail-box">
                <span className="ai-toggle-title">{t("单次使能时长上限（秒）")}</span>
                <div className="ai-input-row">
                  <input
                    type="number"
                    className="text-field mono ai-num-input"
                    aria-label={t("单次使能时长上限（秒）")}
                    data-testid="ai-guard-max-duration"
                    min={0}
                    max={3600}
                    step={1}
                    disabled={draft.level === "off" || actionPending}
                    value={Number.isFinite(draft.guardrails.maxEnableDurationSeconds) ? draft.guardrails.maxEnableDurationSeconds : ""}
                    onChange={(e) => updateGuardrail("maxEnableDurationSeconds", e.target.value === "" ? Number.NaN : Number(e.target.value))}
                  />
                  <div className="ai-chip-row">
                    {[3, 5, 15, 60, 300].map((sec) => (
                      <button
                        key={sec}
                        type="button"
                        className="ai-chip tabular"
                        aria-pressed={draft.guardrails.maxEnableDurationSeconds === sec}
                        disabled={draft.level === "off" || actionPending}
                        onClick={() => updateGuardrail("maxEnableDurationSeconds", sec)}
                      >
                        {sec}s
                      </button>
                    ))}
                  </div>
                </div>
              </div>

              <div className="ai-guardrail-box">
                <span className="ai-toggle-title">{t("心跳续约周期（秒）")}</span>
                <div className="ai-input-row">
                  <input
                    type="number"
                    className="text-field mono ai-num-input"
                    aria-label={t("心跳续约周期（秒）")}
                    data-testid="ai-guard-lease-interval"
                    min={0.05}
                    max={60}
                    step={0.05}
                    disabled={draft.level === "off" || actionPending}
                    value={Number.isFinite(draft.guardrails.leaseIntervalSeconds) ? draft.guardrails.leaseIntervalSeconds : ""}
                    onChange={(e) => updateGuardrail("leaseIntervalSeconds", e.target.value === "" ? Number.NaN : Number(e.target.value))}
                  />
                  <div className="ai-chip-row">
                    {[0.5, 1, 2, 5].map((sec) => (
                      <button
                        key={sec}
                        type="button"
                        className="ai-chip tabular"
                        aria-pressed={draft.guardrails.leaseIntervalSeconds === sec}
                        disabled={draft.level === "off" || actionPending}
                        onClick={() => updateGuardrail("leaseIntervalSeconds", sec)}
                      >
                        {sec}s
                      </button>
                    ))}
                  </div>
                </div>
              </div>

              <div className="ai-guardrail-box">
                <span className="ai-toggle-title">
                  {t("虚拟摇杆输出限幅")}
                  <span className="mono tabular">
                    {Math.round(draft.guardrails.maxStickMagnitude * 100)}% ({draft.guardrails.maxStickMagnitude.toFixed(2)})
                  </span>
                </span>
                <div className="ai-input-row">
                  <input
                    type="range"
                    className="ai-range"
                    aria-label={t("虚拟摇杆输出限幅")}
                    data-testid="ai-guard-max-stick"
                    min={0}
                    max={100}
                    step={5}
                    disabled={draft.level === "off" || actionPending}
                    value={Math.round(draft.guardrails.maxStickMagnitude * 100)}
                    onChange={(e) => updateGuardrail("maxStickMagnitude", Number(e.target.value) / 100)}
                  />
                  <div className="ai-chip-row">
                    {[0, 0.25, 0.5, 1].map((mag) => (
                      <button
                        key={mag}
                        type="button"
                        className="ai-chip tabular"
                        aria-pressed={Math.abs(draft.guardrails.maxStickMagnitude - mag) < 1e-6}
                        disabled={draft.level === "off" || actionPending}
                        onClick={() => updateGuardrail("maxStickMagnitude", mag)}
                      >
                        {Math.round(mag * 100)}%
                      </button>
                    ))}
                  </div>
                </div>
              </div>

              <div className="ai-guardrail-box">
                <span className="ai-toggle-title">{t("空闲自动撤权时长（秒）")}</span>
                <div className="ai-input-row">
                  <input
                    type="number"
                    className="text-field mono ai-num-input"
                    aria-label={t("空闲自动撤权时长（秒）")}
                    data-testid="ai-guard-idle-revoke"
                    min={1}
                    max={86400}
                    step={10}
                    disabled={draft.level === "off" || actionPending}
                    value={Number.isFinite(draft.guardrails.idleRevokeSeconds) ? draft.guardrails.idleRevokeSeconds : ""}
                    onChange={(e) => updateGuardrail("idleRevokeSeconds", e.target.value === "" ? Number.NaN : Number(e.target.value))}
                  />
                  <div className="ai-chip-row">
                    {[60, 300, 600, 1800].map((sec) => (
                      <button
                        key={sec}
                        type="button"
                        className="ai-chip tabular"
                        aria-pressed={draft.guardrails.idleRevokeSeconds === sec}
                        disabled={draft.level === "off" || actionPending}
                        onClick={() => updateGuardrail("idleRevokeSeconds", sec)}
                      >
                        {sec}s
                      </button>
                    ))}
                  </div>
                </div>
              </div>

              <div className="ai-guardrail-box">
                <span className="ai-toggle-title">{t("允许的模式白名单")}</span>
                <div className="ai-chip-row" role="group" aria-label={t("允许的模式白名单")}>
                  {AI_MODES.map((mode) => {
                    const locked = mode === "practice";
                    const pressed = !locked && draft.guardrails.allowedModes.includes(mode);
                    return (
                      <button
                        key={mode}
                        type="button"
                        className="ai-chip"
                        data-testid={`ai-guard-mode-${mode}`}
                        aria-pressed={pressed}
                        disabled={locked || draft.level === "off" || actionPending}
                        title={locked ? t("桌面 AI 控制子集不含单机练习赛") : undefined}
                        onClick={() => toggleAllowedMode(mode)}
                      >
                        {modeLabel(mode)}
                      </button>
                    );
                  })}
                </div>
              </div>

              <div className="ai-guardrail-box">
                <div className="ai-toggle-row">
                  <span className="ai-toggle-title">{t("允许发送虚拟手柄输入")}</span>
                  <ToggleSwitch
                    checked={draft.guardrails.allowVirtualInput}
                    disabled={draft.level === "off" || actionPending}
                    label={t("允许发送虚拟手柄输入")}
                    testId="ai-guard-virtual-input"
                    onChange={(next) => updateGuardrail("allowVirtualInput", next)}
                  />
                </div>
              </div>

              <div className="ai-guardrail-box span-full">
                <div className="ai-toggle-row">
                  <span className="ai-toggle-title">{t("允许写入 NT4 调参数据")}</span>
                  <ToggleSwitch
                    checked={draft.guardrails.allowNT4Write}
                    disabled={draft.level === "off" || actionPending}
                    label={t("允许写入 NT4 调参数据")}
                    testId="ai-guard-nt4-write"
                    onChange={(next) => updateGuardrail("allowNT4Write", next)}
                  />
                </div>
                <div className="ai-input-row">
                  <input
                    type="text"
                    className="text-field mono ai-text-input"
                    placeholder={t("输入前缀，例如 /Tuning/")}
                    aria-label={t("NT4 写入主题前缀白名单")}
                    data-testid="ai-guard-prefix-input"
                    disabled={draft.level === "off" || actionPending}
                    value={prefixInput}
                    onChange={(e) => { setPrefixInput(e.target.value); setPrefixError(""); }}
                    onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); handleAddPrefix(); } }}
                  />
                  <button
                    type="button"
                    className="btn"
                    data-testid="ai-guard-prefix-add"
                    disabled={draft.level === "off" || actionPending || !prefixInput.trim()}
                    onClick={handleAddPrefix}
                  >
                    <Symbol name="plus" size={12} weight="medium" />
                    {t("添加前缀")}
                  </button>
                </div>
                {prefixError ? <div className="ai-validation-list">{prefixError}</div> : null}
                <div className="ai-chip-row" data-testid="ai-guard-prefix-list">
                  {draft.guardrails.nt4WritePrefixAllowlist.length > 0 ? (
                    draft.guardrails.nt4WritePrefixAllowlist.map((prefix) => (
                      <span key={prefix} className="ai-prefix-tag">
                        <span>{prefix}</span>
                        <button
                          type="button"
                          className="ai-prefix-remove"
                          aria-label={`${t("移除")} ${prefix}`}
                          disabled={draft.level === "off" || actionPending}
                          onClick={() => handleRemovePrefix(prefix)}
                        >
                          <Symbol name="xmark.circle.fill" size={12} />
                        </button>
                      </span>
                    ))
                  ) : (
                    <span className="caption secondary">{t("当前不限 NT4 写入主题")}</span>
                  )}
                </div>
              </div>

              <div className="ai-guardrail-box span-full">
                <div className="ai-toggle-title">
                  {t("高危维护操作（本阶段硬禁用）")}
                  <StatusBadge tone="neutral" symbol="lock.shield">{t("本阶段禁用")}</StatusBadge>
                </div>
                <div className="ai-toggle-row">
                  <span className="callout secondary">{t("允许重启机器人代码（Restart Robot Code）")}</span>
                  <ToggleSwitch
                    checked={false}
                    disabled
                    label={t("允许重启机器人代码（Restart Robot Code）")}
                    testId="ai-guard-restart-code"
                    onChange={() => undefined}
                  />
                </div>
                <div className="ai-toggle-row">
                  <span className="callout secondary">{t("允许重启主控（Reboot roboRIO）")}</span>
                  <ToggleSwitch
                    checked={false}
                    disabled
                    label={t("允许重启主控（Reboot roboRIO）")}
                    testId="ai-guard-reboot-rio"
                    onChange={() => undefined}
                  />
                </div>
              </div>
            </div>
          </div>
        </details>
      </Panel>

      {/* 6. Collapsible Audit Log & JSONL Export */}
      <details className="ai-disclosure-card" open={isAuditExpanded} data-testid="ai-disclosure-audit">
        <summary
          className="ai-disclosure-card-summary"
          data-testid="ai-toggle-audit"
          onClick={(e) => {
            e.preventDefault();
            setAuditOpen((prev) => !prev);
          }}
        >
          <span className="ai-disclosure-chevron">
            {isAuditExpanded
              ? <Symbol name="chevron.down" size={9} weight="semibold" />
              : <Symbol name="chevron.right" size={10} weight="semibold" />}
          </span>
          <span className="panel-title">{t("审计日志")}</span>
          <span className="ai-grow" />
          <span className={`caption mono${auditError && !auditNotInitialized ? " tone-danger" : " secondary"}`}>
            {auditSummary}
          </span>
        </summary>

        <div className="ai-disclosure-card-body">
          <div className="ai-toolbar">
            <select
              className="ai-select"
              aria-label={t("每页条数")}
              data-testid="ai-audit-limit"
              value={auditLimit}
              onChange={(e) => handleAuditLimitChange(Number(e.target.value))}
            >
              {[20, 50, 100].map((size) => (
                <option key={size} value={size}>{format("%d 条 / 页", size)}</option>
              ))}
            </select>

            <div className="ai-chip-row" role="group" aria-label={t("筛选本页")}>
              {(["all", "allowed", "denied", "failed", "event"] as const).map((choice) => (
                <button
                  key={choice}
                  type="button"
                  className="ai-chip"
                  data-testid={`ai-audit-filter-${choice}`}
                  aria-pressed={auditDecisionFilter === choice}
                  onClick={() => setAuditDecisionFilter(choice)}
                >
                  {choice === "all" ? t("全部") : auditDecisionLabel(choice)}
                </button>
              ))}
            </div>

            <span className="ai-grow" />

            <button
              type="button"
              className="btn"
              data-testid="ai-audit-refresh"
              disabled={auditLoading}
              onClick={handleAuditRefresh}
            >
              <Symbol name="arrow.clockwise" size={12} weight="medium" />
              {t("刷新日志")}
            </button>
            <button
              type="button"
              className="btn tinted"
              data-testid="ai-audit-export"
              disabled={exporting || auditLoading || auditError !== null || !auditPage}
              onClick={() => { void handleAuditExport(); }}
            >
              <Symbol name="arrow.down.to.line" size={12} weight="medium" />
              {exporting ? t("正在导出…") : t("导出当前页 JSONL")}
            </button>
          </div>

          {exportError ? (
            <div className="ai-banner tone-danger" data-testid="ai-audit-export-error">
              <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
              <div className="ai-banner-body">
                <span className="ai-banner-title">{errorCodeLabel(exportError.code)}</span>
                <span className="ai-banner-text">{errorReasonMessage(exportError.reason, exportError.code)}</span>
              </div>
            </div>
          ) : null}

          {exportState ? (
            <div className="ai-export-box" data-testid="ai-audit-export-result">
              <div className="ai-toolbar">
                <span className="callout w-medium">
                  {exportState.lines > 0
                    ? format("已导出 %d 行 JSONL（%d 字节）", exportState.lines, exportState.bytes)
                    : t("当前页没有可导出的审计记录。")}
                </span>
                {exportState.lines > 0 ? (
                  <StatusBadge tone="success" symbol="checkmark.circle.fill">
                    {exportState.delivery === "picker"
                      ? t("已保存到本地文件")
                      : exportState.delivery === "download"
                        ? t("已触发浏览器/WebView 下载")
                        : t("已生成 JSONL（可复制或另存）")}
                  </StatusBadge>
                ) : null}
                <span className="ai-grow" />
                {exportState.lines > 0 ? (
                  <>
                    <button type="button" className="btn" data-testid="ai-audit-copy-jsonl" onClick={() => { void handleCopyExport(); }}>
                      <Symbol name="doc.on.doc" size={12} weight="medium" />
                      {exportState.copied ? t("已复制") : t("复制 JSONL")}
                    </button>
                    <button
                      type="button"
                      className="btn"
                      onClick={() => setExportState((prev) => (prev ? { ...prev, showPreview: !prev.showPreview } : prev))}
                    >
                      {exportState.showPreview ? t("收起预览") : t("展开预览")}
                    </button>
                  </>
                ) : null}
                <button type="button" className="btn" onClick={() => setExportState(null)}>
                  {t("清空导出预览")}
                </button>
              </div>
              {exportState.showPreview && exportState.jsonl ? (
                <pre className="ai-pre" data-testid="ai-audit-jsonl-preview">
                  {escapeUntrustedText(exportState.jsonl, 8192).text}
                </pre>
              ) : null}
            </div>
          ) : null}

          {auditNotInitialized ? (
            <div className="ai-empty-inline" data-testid="ai-audit-uninitialized">
              <span className="callout w-medium">{t("暂无审计记录")}</span>
              <span className="caption secondary">{t("本地审计目录尚未初始化（首次启动本机监听后自动创建）。")}</span>
            </div>
          ) : auditError ? (
            <div className="ai-banner tone-danger" data-testid="ai-audit-error">
              <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
              <div className="ai-banner-body">
                <span className="ai-banner-title">{t("审计日志读取失败")} · {errorCodeLabel(auditError.code)}</span>
                <span className="ai-banner-text">{errorReasonMessage(auditError.reason, auditError.code)}</span>
              </div>
            </div>
          ) : auditPage && visibleAuditIndices.length > 0 ? (
            <div className="ai-table-wrap" data-testid="ai-audit-table">
              <table className="ai-table">
                <thead>
                  <tr>
                    <th>{t("序号")}</th>
                    <th>{t("时间")}</th>
                    <th>{t("判定")}</th>
                    <th>{t("会话")}</th>
                    <th>{t("动作")}</th>
                    <th>{t("错误 / 原因")}</th>
                    <th>{t("参数（不可信）")}</th>
                  </tr>
                </thead>
                <tbody>
                  {visibleAuditIndices.map((idx) => {
                    const rec = auditPage.records[idx];
                    const decisionTone: BadgeTone =
                      rec.decision === "allowed" ? "success"
                        : rec.decision === "denied" ? "warning"
                          : rec.decision === "failed" ? "danger"
                            : "neutral";
                    const paramsText = formatUntrustedJSON(rec.params, 260);
                    return (
                      <tr key={auditRowKeys[idx]} data-testid={auditRowTestIds[idx]} data-audit-seq={rec.seq}>
                        <td className="ai-cell-mono">#{rec.seq}</td>
                        <td className="ai-cell-mono">{formatAuditTime(rec.time)}</td>
                        <td><StatusBadge tone={decisionTone}>{auditDecisionLabel(rec.decision)}</StatusBadge></td>
                        <td className="ai-cell-mono">{escapeUntrustedText(rec.session, 32).text}</td>
                        <td className="ai-cell-mono">{escapeUntrustedText(rec.action, 64).text}</td>
                        <td>
                          {rec.errorCode || rec.reason ? (
                            <div className="ai-cell-stack">
                              {rec.errorCode ? <span className="mono">{escapeUntrustedText(rec.errorCode, 48).text}</span> : null}
                              {rec.reason ? <span className="secondary">{stopReasonLabel(rec.reason)}</span> : null}
                            </div>
                          ) : "—"}
                        </td>
                        <td className="ai-cell-mono">
                          {paramsText.text}
                          {paramsText.truncated ? "…" : ""}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          ) : (
            <div className="ai-empty-inline" data-testid="ai-audit-empty">
              <span className="callout w-medium">{t("暂无审计记录")}</span>
            </div>
          )}

          <div className="ai-pagination">
            <span className="caption secondary tabular" data-testid="ai-audit-page-info">
              {format("第 %d 页 · 本页 %d 条", auditCursorStack.length, auditPage?.records.length ?? 0)}
              {auditDecisionFilter !== "all" && auditPage
                ? ` · ${format("显示 %d / %d 条", visibleAuditIndices.length, auditPage.records.length)}`
                : ""}
              {" · "}
              {auditPage && auditPage.nextBefore !== null ? t("还有更早记录") : t("已到末页")}
            </span>
            <span className="ai-grow" />
            <button
              type="button"
              className="btn"
              data-testid="ai-audit-prev"
              disabled={auditLoading || auditCursorStack.length <= 1}
              onClick={handleAuditPrev}
            >
              {t("上一页（较新）")}
            </button>
            <button
              type="button"
              className="btn"
              data-testid="ai-audit-next"
              disabled={auditLoading || !auditPage || auditPage.nextBefore === null}
              onClick={handleAuditNext}
            >
              {t("下一页（更早）")}
            </button>
          </div>
        </div>
      </details>

      {/* 7. Collapsible CLI Installation & Health Check */}
      <details className="ai-disclosure-card" open={isCliExpanded} data-testid="ai-disclosure-cli">
        <summary
          className="ai-disclosure-card-summary"
          data-testid="ai-toggle-cli"
          onClick={(e) => {
            e.preventDefault();
            setCliOpen((prev) => !prev);
          }}
        >
          <span className="ai-disclosure-chevron">
            {isCliExpanded
              ? <Symbol name="chevron.down" size={9} weight="semibold" />
              : <Symbol name="chevron.right" size={10} weight="semibold" />}
          </span>
          <span className="panel-title">{t("CLI 安装与健康")}</span>
          <span className="ai-grow" />
          {cliHealth ? (
            <StatusBadge
              tone={cliStale || cliError ? "warning" : cliHealth.healthy ? "success" : "warning"}
              symbol={cliStale || cliError ? "exclamationmark.triangle.fill" : cliHealth.healthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"}
              testId="ai-cli-overall-badge"
            >
              {cliStale || cliError
                ? t("CLI 状态已过期")
                : cliHealth.healthy
                  ? t("CLI 状态健康")
                  : t("CLI 需要处理")}
            </StatusBadge>
          ) : cliError ? (
            <StatusBadge tone="danger" symbol="exclamationmark.triangle.fill">{t("CLI 检查失败")}</StatusBadge>
          ) : (
            <span className="caption secondary">{t("尚未检查")}</span>
          )}
        </summary>

        <div className="ai-disclosure-card-body">
          <div className="ai-toolbar">
            <button
              type="button"
              className="btn"
              data-testid="ai-cli-health"
              disabled={cliLoading}
              onClick={() => { void runCLIAction("health"); }}
            >
              <Symbol name="arrow.clockwise" size={12} weight="medium" />
              {t("重新检查")}
            </button>
            <button
              type="button"
              className="btn tinted"
              data-testid="ai-cli-install"
              disabled={cliLoading || (cliHealth !== null && (!cliHealth.binaryAvailable || cliHealth.installed))}
              onClick={() => { void runCLIAction("install"); }}
            >
              <Symbol name="terminal" size={12} weight="medium" />
              {t("安装 CLI 链接")}
            </button>
            <button
              type="button"
              className="btn"
              data-testid="ai-cli-uninstall"
              disabled={cliLoading || (cliHealth !== null && !cliHealth.installed)}
              onClick={() => { void runCLIAction("uninstall"); }}
            >
              <Symbol name="trash" size={12} weight="medium" />
              {t("卸载 CLI 链接")}
            </button>
            {cliStale || cliError ? (
              <StatusBadge tone="warning" symbol="exclamationmark.triangle.fill" testId="ai-cli-stale-badge">
                {t("旧数据（刷新失败）")}
              </StatusBadge>
            ) : null}
          </div>

          {cliError ? (
            <div className="ai-banner tone-danger" data-testid="ai-cli-error">
              <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
              <div className="ai-banner-body">
                <span className="ai-banner-title">{t("CLI 检查失败")} · {errorCodeLabel(cliError.code)}</span>
                <span className="ai-banner-text">{errorReasonMessage(cliError.reason, cliError.code)}</span>
              </div>
            </div>
          ) : null}

          {cliHealth ? (
            <>
              {cliStale || cliError ? (
                <div className="ai-banner tone-warning" data-testid="ai-cli-stale-banner">
                  <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
                  <div className="ai-banner-body">
                    <span className="ai-banner-title">{t("CLI 状态已过期")}</span>
                    <span className="ai-banner-text">
                      {t("最近一次 CLI 健康检查失败，下方展示的是此前缓存的旧数据，可能与当前监听状态不一致；请点击「重新检查」刷新。")}
                    </span>
                  </div>
                </div>
              ) : null}

              <div className="ai-health-grid" data-testid="ai-cli-health-grid">
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("随包 CLI 二进制")}</span>
                  <StatusBadge tone={cliHealth.binaryAvailable ? "success" : "danger"}>
                    {cliHealth.binaryAvailable ? t("可用") : t("缺失或不可信")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("受管符号链接")}</span>
                  <StatusBadge tone={cliHealth.pathIssue ? "danger" : cliHealth.installed ? "success" : "neutral"}>
                    {cliHealth.pathIssue ? t("路径异常") : cliHealth.installed ? t("已安装") : t("未安装")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("位于 PATH 中")}</span>
                  <StatusBadge tone={cliHealth.onPath ? "success" : "warning"}>
                    {cliHealth.onPath ? t("是") : t("否")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("PATH 同名遮蔽")}</span>
                  <StatusBadge tone={cliHealth.shadowed ? "warning" : "success"}>
                    {cliHealth.shadowed ? t("存在前置同名程序") : t("无遮蔽")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("IPC 监听")}</span>
                  <StatusBadge tone={cliHealth.listening ? "success" : "neutral"}>
                    {cliHealth.listening ? t("监听中") : t("未监听")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("令牌文件")}</span>
                  <StatusBadge tone={cliHealth.tokenReady ? "success" : "neutral"}>
                    {cliHealth.tokenReady ? t("凭据一致") : t("未就绪")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("会话计数")}</span>
                  <span className="ai-kv-value tabular">{cliHealth.authenticatedSessions}</span>
                </div>
              </div>

              {cliHealth.pathIssue ? (
                <div className="ai-banner tone-warning" data-testid="ai-cli-path-issue-hint">
                  <span className="ai-banner-icon"><Symbol name="exclamationmark.triangle.fill" size={14} weight="semibold" /></span>
                  <div className="ai-banner-body">
                    <span className="ai-banner-title">
                      {t("受管路径诊断")} · <span className="mono">{escapeUntrustedText(cliHealth.pathIssue, 64).text}</span>
                    </span>
                    <span className="ai-banner-text">{cliPathIssueMessage(cliHealth.pathIssue)}</span>
                  </div>
                </div>
              ) : null}
              {!cliHealth.binaryAvailable ? (
                <div className="callout warning-text" data-testid="ai-cli-missing-hint">
                  {t("当前构建未找到可信的随包 CLI 二进制，无法安装符号链接。")}
                </div>
              ) : null}
              {!cliHealth.onPath ? (
                <div className="callout secondary" data-testid="ai-cli-path-hint">
                  {t("~/.local/bin 尚未加入当前 PATH，请手动在终端配置中添加该目录（宿主不会改动您的启动脚本）。")}
                </div>
              ) : null}
              {cliHealth.shadowed ? (
                <div className="callout warning-text" data-testid="ai-cli-shadowed-hint">
                  {t("PATH 中存在先于 ~/.local/bin 的同名 msds-ai-cli，可能遮蔽本应用管理的版本。")}
                </div>
              ) : null}
            </>
          ) : cliError && snap ? (
            <div className="ai-cell-stack" data-testid="ai-cli-fallback-diagnostics">
              <span className="caption secondary">
                {t("由于 CLI 路径检查失败，下方仅回退展示监控快照中的监听与会话数（令牌状态未知）。")}
              </span>
              <div className="ai-health-grid">
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("IPC 监听")}</span>
                  <StatusBadge tone={snap.listening ? "success" : "neutral"}>
                    {snap.listening ? t("监听中") : t("未监听")}
                  </StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("令牌文件")}</span>
                  <StatusBadge tone="neutral">{t("未知")}</StatusBadge>
                </div>
                <div className="ai-health-item">
                  <span className="ai-kv-label">{t("会话计数")}</span>
                  <span className="ai-kv-value tabular">{snap.sessions.length}</span>
                </div>
              </div>
            </div>
          ) : (
            <div className="callout secondary">{t("尚未检查")}</div>
          )}
        </div>
      </details>
    </div>
  );
}
