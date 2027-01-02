// Connection draft — port of ConnectionDraft (DSStyle.swift) + persisted applied settings.
// Shared store survives tab switches, auto-starts once on launch from AppShell, and never
// double-invokes configure/start after Apply.
import { useCallback, useEffect, useState } from "react";
import { core } from "./core";

export type Target = { kind: "team"; team: number } | { kind: "manual"; ip: string };

export interface ConnectionDraft {
  targetText: string;
  protocolKind: number;
}

export interface AppliedConnection extends ConnectionDraft {
  team: number;
  manualIp: string | null;
}

const STORAGE_KEY = "matchsticks.driverStaion.connection";

export function parseTarget(text: string): Target | null {
  const value = text.trim();
  if (value.includes(".")) {
    if (!/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.test(value)) return null;
    const ok = value.split(".").every((p) => Number(p) <= 255);
    return ok ? { kind: "manual", ip: value } : null;
  }
  if (!/^\d+$/.test(value)) return null;
  return { kind: "team", team: Number(value) };
}

function loadApplied(): AppliedConnection | null {
  try {
    if (typeof localStorage === "undefined") return null;
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? (JSON.parse(raw) as AppliedConnection) : null;
  } catch {
    return null;
  }
}

interface ConnectionStoreState {
  applied: AppliedConnection | null;
  draft: ConnectionDraft;
  running: boolean;
}

let store: ConnectionStoreState | null = null;
let autoStarted = false;
const listeners = new Set<() => void>();

function getStore(): ConnectionStoreState {
  if (store === null) {
    const applied = loadApplied();
    store = {
      applied,
      draft: applied ? { targetText: applied.targetText, protocolKind: applied.protocolKind } : { targetText: "", protocolKind: 0 },
      running: false,
    };
  }
  return store;
}

function emit(): void {
  for (const listener of listeners) listener();
}

/** Called once from AppShell at launch (skipped in ?reference=1 mode) to restore saved robot search. */
export function useAutoStartConnection(enabled: boolean): void {
  useEffect(() => {
    if (!enabled || autoStarted) return;
    const initial = getStore().applied;
    if (!initial) return;
    autoStarted = true;
    core.configure(initial.team, initial.manualIp, initial.protocolKind).then((rc) => {
      if (rc === 0) return core.start();
      return rc;
    }).then((rc) => {
      store = { ...getStore(), running: rc === 0 };
      emit();
    }).catch(() => {
      store = { ...getStore(), running: false };
      emit();
    });
  }, [enabled]);
}

export function useConnection(): {
  draft: ConnectionDraft;
  setDraft: (d: ConnectionDraft) => void;
  applied: AppliedConnection | null;
  running: boolean;
  apply: (override?: ConnectionDraft) => Promise<string | null>;
  revert: () => void;
} {
  const [state, setState] = useState<ConnectionStoreState>(() => getStore());

  useEffect(() => {
    const sync = () => setState(getStore());
    listeners.add(sync);
    sync();
    return () => {
      listeners.delete(sync);
    };
  }, []);

  const setDraft = useCallback((d: ConnectionDraft) => {
    store = { ...getStore(), draft: d };
    emit();
  }, []);

  const revert = useCallback(() => {
    const current = getStore();
    if (current.applied) {
      store = {
        ...current,
        draft: { targetText: current.applied.targetText, protocolKind: current.applied.protocolKind },
      };
      emit();
    }
  }, []);

  const apply = useCallback(async (override?: ConnectionDraft) => {
    const draft = override ?? getStore().draft;
    const target = parseTarget(draft.targetText);
    if (!target) return "invalid-target";
    const team = target.kind === "team" ? target.team : 0;
    const manualIp = target.kind === "manual" ? target.ip : null;
    const next: AppliedConnection = { ...draft, team, manualIp };
    autoStarted = true;
    const rc = await core.configure(team, manualIp, draft.protocolKind);
    if (rc !== 0) return `configure-${rc}`;
    const started = await core.start();
    if (started !== 0) return `start-${started}`;
    await core.refresh();
    store = { applied: next, draft, running: true };
    try {
      if (typeof localStorage !== "undefined") {
        localStorage.setItem(STORAGE_KEY, JSON.stringify(next));
      }
    } catch {
      /* storage unavailable */
    }
    emit();
    return null;
  }, []);

  return { draft: state.draft, setDraft, applied: state.applied, running: state.running, apply, revert };
}

/** Test-only helper to clear module-level connection state between isolated test runs. */
export function resetConnectionStoreForTests(): void {
  store = null;
  autoStarted = false;
  listeners.clear();
}
