// Shared React store & adaptive polling controller for AI Control & Permissions (ADR-0025).
import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react";
import {
  AI_STALE_ACTIVE_MS,
  AI_STALE_IDLE_MS,
  aiClient,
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

export function useAIHostController(options: {
  activePage: boolean;
  frozenFixture?: { snapshot: AISnapshot | null; stale?: boolean; loadError?: AIHostError | null } | null;
}): AIHostStateView {
  const { activePage, frozenFixture } = options;
  const [snapshot, setSnapshot] = useState<AISnapshot | null>(frozenFixture ? frozenFixture.snapshot : null);
  const [loading, setLoading] = useState<boolean>(!frozenFixture);
  const [lastUpdatedAt, setLastUpdatedAt] = useState<number | null>(frozenFixture?.snapshot ? Date.now() : null);
  const [loadError, setLoadError] = useState<AIHostError | null>(frozenFixture?.loadError ?? null);
  const [actionError, setActionError] = useState<AIHostError | null>(null);
  const [consecutiveFailures, setConsecutiveFailures] = useState(0);
  const [busy, setBusy] = useState(false);
  const [stopping, setStopping] = useState(false);
  const [now, setNow] = useState(() => Date.now());

  const mountedRef = useRef(true);
  // Monotonic sequence for snapshot freshness ordering.
  const snapshotSeqRef = useRef(0);
  const appliedSeqRef = useRef(0);
  // Monotonic epoch incremented on every emergency pause/cutoff so older ordinary
  // requests or background polls can never overwrite a newer stop state.
  const stopEpochRef = useRef(0);
  const activeStopCountRef = useRef(0);
  const normalInFlightRef = useRef(0);
  // Decoupled sequence for user action errors so background refresh() never swallows failures.
  const actionSeqRef = useRef(0);
  const lastActionOutcomeSeqRef = useRef(0);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const applySnapshotResult = useCallback((result: AIResult<AISnapshot>): boolean => {
    if (!mountedRef.current) return false;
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
    const actionTicket = ++actionSeqRef.current;
    lastActionOutcomeSeqRef.current = Math.max(lastActionOutcomeSeqRef.current, actionTicket);
    setActionError(result.error);
    return false;
  }, []);

  const refresh = useCallback(async () => {
    if (frozenFixture || !mountedRef.current) return;
    // Do not let background polling race with an in-flight pause/cutoff command.
    if (activeStopCountRef.current > 0) return;
    const myStopEpoch = stopEpochRef.current;
    const seq = ++snapshotSeqRef.current;
    let result: AIResult<AISnapshot>;
    try {
      result = await aiClient.snapshot();
    } catch {
      result = { ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } };
    }
    if (!mountedRef.current) return;
    if (myStopEpoch < stopEpochRef.current || activeStopCountRef.current > 0) return;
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
    const isStop = actionOptions?.priority === "stop";
    const actionTicket = ++actionSeqRef.current;
    const seq = ++snapshotSeqRef.current;
    let myStopEpoch: number;

    if (isStop) {
      stopEpochRef.current += 1;
      myStopEpoch = stopEpochRef.current;
      activeStopCountRef.current += 1;
      if (mountedRef.current) {
        setStopping(true);
        setActionError(null);
      }
    } else {
      myStopEpoch = stopEpochRef.current;
      normalInFlightRef.current += 1;
      if (mountedRef.current) {
        setBusy(true);
        setActionError(null);
      }
    }

    try {
      let result: AIResult<AISnapshot>;
      try {
        result = await action();
      } catch {
        result = { ok: false, error: { code: "IPC_ERROR", reason: "invoke_rejected" } };
      }

      if (!mountedRef.current) return result;

      // Discard stale ordinary or superseded stop responses once a newer stop has been issued.
      const supersededByNewerStop = myStopEpoch < stopEpochRef.current;
      if (!supersededByNewerStop) {
        if (result.ok) {
          if (isStop || seq >= appliedSeqRef.current) {
            appliedSeqRef.current = Math.max(appliedSeqRef.current, seq);
            setSnapshot(result.data);
            setLastUpdatedAt(Date.now());
            setLoadError(null);
            setConsecutiveFailures(0);
            setLoading(false);
          }
          if (actionTicket >= lastActionOutcomeSeqRef.current) {
            lastActionOutcomeSeqRef.current = actionTicket;
            setActionError(null);
          }
        } else if (actionTicket >= lastActionOutcomeSeqRef.current) {
          lastActionOutcomeSeqRef.current = actionTicket;
          setActionError(result.error);
        }
      }
      return result;
    } finally {
      if (isStop) {
        activeStopCountRef.current = Math.max(0, activeStopCountRef.current - 1);
        if (mountedRef.current) {
          setStopping(activeStopCountRef.current > 0);
        }
      } else {
        normalInFlightRef.current = Math.max(0, normalInFlightRef.current - 1);
        if (mountedRef.current) {
          setBusy(normalInFlightRef.current > 0);
        }
      }
    }
  }, [frozenFixture]);

  const clearActionError = useCallback(() => setActionError(null), []);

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
      actionError: null,
      busy: false,
      stopping: false,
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
