// Shared React store & adaptive polling controller for AI Control & Permissions (ADR-0025).
import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react";
import {
  AI_STALE_ACTIVE_MS,
  AI_STALE_IDLE_MS,
  aiClient,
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
  const [now, setNow] = useState(() => Date.now());

  const seqRef = useRef(0);

  const applySnapshotResult = useCallback((result: AIResult<AISnapshot>): boolean => {
    seqRef.current += 1;
    if (result.ok) {
      setSnapshot(result.data);
      setLastUpdatedAt(Date.now());
      setLoadError(null);
      setConsecutiveFailures(0);
      setLoading(false);
      return true;
    }
    setActionError(result.error);
    return false;
  }, []);

  const refresh = useCallback(async () => {
    if (frozenFixture) return;
    const ticket = ++seqRef.current;
    const result = await aiClient.snapshot();
    if (ticket < seqRef.current) return;
    setLoading(false);
    if (result.ok) {
      setSnapshot(result.data);
      setLastUpdatedAt(Date.now());
      setLoadError(null);
      setConsecutiveFailures(0);
    } else {
      setLoadError(result.error);
      setConsecutiveFailures((n) => n + 1);
    }
  }, [frozenFixture]);

  const runSnapshotAction = useCallback(async (action: () => Promise<AIResult<AISnapshot>>): Promise<AIResult<AISnapshot>> => {
    if (frozenFixture) {
      return { ok: false, error: { code: "UNAVAILABLE", reason: "desktop_unavailable" } };
    }
    setBusy(true);
    setActionError(null);
    const ticket = ++seqRef.current;
    try {
      const result = await action();
      if (ticket >= seqRef.current) {
        if (result.ok) {
          setSnapshot(result.data);
          setLastUpdatedAt(Date.now());
          setLoadError(null);
          setConsecutiveFailures(0);
          setLoading(false);
        } else {
          setActionError(result.error);
        }
      }
      return result;
    } finally {
      setBusy(false);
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
    refresh,
    applySnapshotResult,
    runSnapshotAction,
    clearActionError,
  };
}

export function AIHostProvider({ value, children }: { value: AIHostStateView; children: ReactNode }) {
  return <AIHostContext.Provider value={value}>{children}</AIHostContext.Provider>;
}
