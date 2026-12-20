// Shared React store & adaptive polling controller for AI Control & Permissions (ADR-0025).
import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react";
import {
  AI_STALE_ACTIVE_MS,
  AI_STALE_IDLE_MS,
  aiClient,
  type AIActionKind,
  type AIActionOptions,
  type AIHostError,
  type AIHostStateView,
  type AIResult,
  type AISnapshot,
} from "./ai";

const noopAsync = async () => undefined;
const noopAction = async () => ({ ok: false as const, error: { code: "UNAVAILABLE", reason: "desktop_unavailable" } });

const defaultAIHostState: AIHostStateView = {
  snapshot: null,
  loading: false,
  stale: false,
  staleSeconds: 0,
  lastUpdatedAt: null,
  loadError: null,
  actionError: null,
  busy: false,
  stopping: false,
  refresh: noopAsync,
  applySnapshotResult: () => false,
  runSnapshotAction: noopAction,
  clearActionError: () => undefined,
};

const AIHostContext = createContext<AIHostStateView>(defaultAIHostState);

export function useAIHost(): AIHostStateView {
  return useContext(AIHostContext);
}

function resolveActionKind(options?: AIActionOptions): AIActionKind {
  if (options?.kind === "cutoff" || options?.kind === "pause" || options?.kind === "normal") {
    return options.kind;
  }
  return options?.priority === "stop" ? "cutoff" : "normal";
}

function isStickyStopError(error: AIHostError | null): boolean {
  return error?.action === "cutoff" || error?.action === "pause";
}

export interface AIFrozenFixture {
  snapshot: AISnapshot | null;
  stale?: boolean;
  loadError?: AIHostError | null;
  actionError?: AIHostError | null;
  stopping?: boolean;
}

export function useAIHostController(options: {
  activePage: boolean;
  frozenFixture?: AIFrozenFixture | null;
}): AIHostStateView {
  const { activePage, frozenFixture } = options;
  const [snapshot, setSnapshot] = useState<AISnapshot | null>(frozenFixture ? frozenFixture.snapshot : null);
  const [loading, setLoading] = useState<boolean>(!frozenFixture);
  const [lastUpdatedAt, setLastUpdatedAt] = useState<number | null>(frozenFixture?.snapshot ? Date.now() : null);
  const [loadError, setLoadError] = useState<AIHostError | null>(frozenFixture?.loadError ?? null);
  const [actionError, setActionError] = useState<AIHostError | null>(frozenFixture?.actionError ?? null);
  const [consecutiveFailures, setConsecutiveFailures] = useState(0);
  const [busy, setBusy] = useState(false);
  const [stopping, setStopping] = useState(Boolean(frozenFixture?.stopping));
  const [now, setNow] = useState(() => Date.now());

  const mountedRef = useRef(true);
  // Monotonic sequence for snapshot freshness ordering.
  const snapshotSeqRef = useRef(0);
  const appliedSeqRef = useRef(0);
  // Strict priority epochs: cutoff (highest) > pause > normal > background refresh.
  // - stopBarrierRef increments on every pause/cutoff to supersede older normal actions & polls.
  // - cutoffEpochRef increments only on cutoff to supersede older cutoffs and pauses.
  // - pauseEpochRef increments only on pause to supersede older pauses.
  const stopBarrierRef = useRef(0);
  const cutoffEpochRef = useRef(0);
  const pauseEpochRef = useRef(0);
  const activeCutoffCountRef = useRef(0);
  const activePauseCountRef = useRef(0);
  // Tracks in-flight ordinary actions keyed by actionTicket -> stopBarrier at start.
  const inFlightNormalMapRef = useRef<Map<number, number>>(new Map());
  // Decoupled sequence for ordinary action errors so background refresh() never swallows failures.
  const actionSeqRef = useRef(0);
  const lastActionOutcomeSeqRef = useRef(0);
  // Synchronous mirror of actionError to prevent stale closures from swallowing cutoff/pause failures.
  const actionErrorRef = useRef<AIHostError | null>(frozenFixture?.actionError ?? null);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const updateActionError = useCallback((next: AIHostError | null) => {
    actionErrorRef.current = next;
    if (mountedRef.current) {
      setActionError(next);
    }
  }, []);

  const isStopActive = () => activeCutoffCountRef.current > 0 || activePauseCountRef.current > 0;

  const hasActiveNormalInCurrentBarrier = () => {
    const barrier = stopBarrierRef.current;
    for (const entryBarrier of inFlightNormalMapRef.current.values()) {
      if (entryBarrier === barrier) return true;
    }
    return false;
  };

  const applySnapshotResult = useCallback((result: AIResult<AISnapshot>): boolean => {
    if (!mountedRef.current || isStopActive()) return false;
    const seq = ++snapshotSeqRef.current;
    if (result.ok) {
      appliedSeqRef.current = Math.max(appliedSeqRef.current, seq);
      setSnapshot(result.data);
      setLastUpdatedAt(Date.now());
      setLoadError(null);
      setConsecutiveFailures(0);
      setLoading(false);
      return true;
    }
    if (!isStickyStopError(actionErrorRef.current)) {
      const actionTicket = ++actionSeqRef.current;
      lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
      updateActionError(result.error);
    }
    return false;
  }, [updateActionError]);

  const refresh = useCallback(async () => {
    if (frozenFixture || !mountedRef.current) return;
    // Do not let background polling race with an in-flight pause/cutoff command.
    if (isStopActive()) return;
    const myStopBarrier = stopBarrierRef.current;
    const seq = ++snapshotSeqRef.current;
    let result: AIResult<AISnapshot>;
    try {
      result = await aiClient.snapshot();
    } catch {
      result = { ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } };
    }
    if (!mountedRef.current) return;
    if (myStopBarrier < stopBarrierRef.current || isStopActive()) return;
    if (seq < appliedSeqRef.current) return;
    setLoading(false);
    if (result.ok) {
      appliedSeqRef.current = seq;
      setSnapshot(result.data);
      setLastUpdatedAt(Date.now());
      setLoadError(null);
      setConsecutiveFailures(0);
    } else {
      setLoadError(result.error);
      setConsecutiveFailures((n) => n + 1);
    }
  }, [frozenFixture]);

  const runSnapshotAction = useCallback(async (
    action: () => Promise<AIResult<AISnapshot>>,
    actionOptions?: AIActionOptions,
  ): Promise<AIResult<AISnapshot>> => {
    if (frozenFixture) {
      return { ok: false, error: { code: "UNAVAILABLE", reason: "desktop_unavailable" } };
    }
    const kind = resolveActionKind(actionOptions);
    const isStop = kind !== "normal";

    // Fail-closed guard: block conflicting ordinary control operations while a pause or
    // emergency cutoff is waiting on the host, and block duplicate rapid normal clicks.
    if (!isStop) {
      if (isStopActive()) {
        return { ok: false, error: { code: "ABORTED_BY_STOP_REQUEST", reason: "stop_in_progress" } };
      }
      if (hasActiveNormalInCurrentBarrier()) {
        return { ok: false, error: { code: "CONFLICT", reason: "action_in_progress" } };
      }
    }

    const actionTicket = ++actionSeqRef.current;
    const seq = ++snapshotSeqRef.current;
    let myStopBarrier = stopBarrierRef.current;
    let myCutoffEpoch = cutoffEpochRef.current;
    let myPauseEpoch = pauseEpochRef.current;
    let startedDuringCutoff = false;

    if (kind === "cutoff") {
      cutoffEpochRef.current += 1;
      stopBarrierRef.current += 1;
      myCutoffEpoch = cutoffEpochRef.current;
      myStopBarrier = stopBarrierRef.current;
      activeCutoffCountRef.current += 1;
      if (mountedRef.current) {
        setStopping(true);
        // Any earlier normal actions are now superseded by this stop barrier.
        setBusy(false);
        // Keep an existing cutoff failure visible until this retry succeeds (or replaces it on failure).
        if (actionErrorRef.current && actionErrorRef.current.action !== "cutoff") {
          updateActionError(null);
        }
      }
    } else if (kind === "pause") {
      startedDuringCutoff = activeCutoffCountRef.current > 0;
      pauseEpochRef.current += 1;
      stopBarrierRef.current += 1;
      myPauseEpoch = pauseEpochRef.current;
      myCutoffEpoch = cutoffEpochRef.current;
      myStopBarrier = stopBarrierRef.current;
      activePauseCountRef.current += 1;
      if (mountedRef.current) {
        setStopping(true);
        setBusy(false);
        // Never clear a sticky cutoff/pause error merely by starting pause.
        if (actionErrorRef.current && !isStickyStopError(actionErrorRef.current)) {
          updateActionError(null);
        }
      }
    } else {
      myStopBarrier = stopBarrierRef.current;
      inFlightNormalMapRef.current.set(actionTicket, myStopBarrier);
      if (mountedRef.current) {
        setBusy(true);
        // Never let starting an ordinary action swallow an unacknowledged cutoff/pause failure.
        if (actionErrorRef.current && !isStickyStopError(actionErrorRef.current)) {
          updateActionError(null);
        }
      }
    }

    try {
      let result: AIResult<AISnapshot>;
      try {
        const rawResult = await action();
        result = rawResult && typeof rawResult === "object" && typeof rawResult.ok === "boolean"
          ? rawResult
          : { ok: false, error: { code: "INVALID_RESPONSE", reason: "malformed_host_response" } };
      } catch {
        result = { ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } };
      }

      if (!mountedRef.current) return result;

      // Determine whether a higher-priority or newer stop has superseded this response.
      const superseded = kind === "cutoff"
        ? myCutoffEpoch < cutoffEpochRef.current
        : kind === "pause"
          ? startedDuringCutoff ||
            myCutoffEpoch < cutoffEpochRef.current ||
            activeCutoffCountRef.current > 0 ||
            myPauseEpoch < pauseEpochRef.current
          : myStopBarrier < stopBarrierRef.current || isStopActive();

      if (superseded) {
        return { ok: false, error: { code: "ABORTED_BY_STOP_REQUEST", reason: "superseded_by_stop" } };
      }

      if (result.ok) {
        if (isStop || seq >= appliedSeqRef.current) {
          appliedSeqRef.current = Math.max(appliedSeqRef.current, seq);
          setSnapshot(result.data);
          setLastUpdatedAt(Date.now());
          setLoadError(null);
          setConsecutiveFailures(0);
          setLoading(false);
        }
        if (kind === "cutoff") {
          lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
          updateActionError(null);
        } else if (kind === "pause") {
          lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
          // A pause success resolves prior pause/normal errors but never swallows an unacknowledged cutoff failure.
          if (actionErrorRef.current?.action !== "cutoff") {
            updateActionError(null);
          }
        } else if (actionTicket >= lastActionOutcomeSeqRef.current) {
          lastActionOutcomeSeqRef.current = actionTicket;
          // An ordinary action succeeding must never swallow an unacknowledged cutoff or pause failure.
          if (!isStickyStopError(actionErrorRef.current)) {
            updateActionError(null);
          }
        }
        return result;
      }

      const enrichedError: AIHostError = isStop ? { ...result.error, action: kind } : result.error;
      if (kind === "cutoff") {
        lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
        updateActionError(enrichedError);
      } else if (kind === "pause") {
        if (actionErrorRef.current?.action !== "cutoff") {
          lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
          updateActionError(enrichedError);
        }
      } else if (actionTicket >= lastActionOutcomeSeqRef.current && !isStickyStopError(actionErrorRef.current)) {
        lastActionOutcomeSeqRef.current = actionTicket;
        updateActionError(enrichedError);
      }
      return { ok: false, error: enrichedError };
    } finally {
      if (kind === "cutoff") {
        activeCutoffCountRef.current = Math.max(0, activeCutoffCountRef.current - 1);
        if (mountedRef.current) {
          setStopping(isStopActive());
        }
      } else if (kind === "pause") {
        activePauseCountRef.current = Math.max(0, activePauseCountRef.current - 1);
        if (mountedRef.current) {
          setStopping(isStopActive());
        }
      } else {
        inFlightNormalMapRef.current.delete(actionTicket);
        if (mountedRef.current) {
          setBusy(hasActiveNormalInCurrentBarrier());
        }
      }
    }
  }, [frozenFixture, updateActionError]);

  const clearActionError = useCallback(() => {
    updateActionError(null);
  }, [updateActionError]);

  const isBusyActivity = Boolean(
    snapshot && (snapshot.listening || snapshot.pending.length > 0 || snapshot.owner !== null || snapshot.lease.activeLease),
  );
  const hasNonOffPolicy = Boolean(snapshot && snapshot.policy.level !== "off");

  useEffect(() => {
    if (frozenFixture) return;
    void refresh();
    const intervalMs = activePage
      ? (isBusyActivity ? 250 : 1000)
      : (isBusyActivity || hasNonOffPolicy ? 1000 : 2500);
    const timer = window.setInterval(() => { void refresh(); }, intervalMs);
    return () => window.clearInterval(timer);
  }, [activePage, frozenFixture, hasNonOffPolicy, isBusyActivity, refresh]);

  useEffect(() => {
    if (frozenFixture || lastUpdatedAt === null) return;
    const timer = window.setInterval(() => setNow(Date.now()), 500);
    return () => window.clearInterval(timer);
  }, [frozenFixture, lastUpdatedAt]);

  if (frozenFixture) {
    return {
      snapshot: frozenFixture.snapshot,
      loading: false,
      stale: Boolean(frozenFixture.stale),
      staleSeconds: frozenFixture.stale ? 12 : 0,
      lastUpdatedAt: frozenFixture.snapshot ? now : null,
      loadError: frozenFixture.loadError ?? null,
      actionError: frozenFixture.actionError ?? null,
      busy: false,
      stopping: Boolean(frozenFixture.stopping),
      refresh: noopAsync,
      applySnapshotResult: () => false,
      runSnapshotAction: noopAction,
      clearActionError: () => undefined,
    };
  }

  const thresholdMs = activePage || isBusyActivity ? AI_STALE_ACTIVE_MS : AI_STALE_IDLE_MS;
  const elapsedMs = lastUpdatedAt === null ? 0 : Math.max(0, now - lastUpdatedAt);
  const stale = snapshot !== null && (elapsedMs > thresholdMs || consecutiveFailures >= 2);
  const staleSeconds = Math.floor(elapsedMs / 1000);

  return {
    snapshot,
    loading,
    stale,
    staleSeconds,
    lastUpdatedAt,
    loadError,
    actionError,
    busy,
    stopping,
    refresh,
    applySnapshotResult,
    runSnapshotAction,
    clearActionError,
  };
}

export function AIHostProvider({ value, children }: { value: AIHostStateView; children: ReactNode }) {
  return <AIHostContext.Provider value={value}>{children}</AIHostContext.Provider>;
}
