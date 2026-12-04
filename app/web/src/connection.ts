// Connection draft — port of ConnectionDraft (DSStyle.swift) + persisted applied settings.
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
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? (JSON.parse(raw) as AppliedConnection) : null;
  } catch {
    return null;
  }
}

export function useConnection(): {
  draft: ConnectionDraft;
  setDraft: (d: ConnectionDraft) => void;
  applied: AppliedConnection | null;
  running: boolean;
  apply: (override?: ConnectionDraft) => Promise<string | null>;
  revert: () => void;
} {
  const [applied, setApplied] = useState<AppliedConnection | null>(loadApplied);
  const [draftState, setDraftState] = useState<ConnectionDraft>(() => {
    const a = loadApplied();
    return a ? { targetText: a.targetText, protocolKind: a.protocolKind } : { targetText: "", protocolKind: 0 };
  });
  const [running, setRunning] = useState(false);

  // Same as the SwiftUI app: at launch, configure the core from the last applied settings and start searching.
  useEffect(() => {
    if (!applied) return;
    core.configure(applied.team, applied.manualIp, applied.protocolKind).then((rc) => {
      if (rc === 0) return core.start();
      return rc;
    }).then((rc) => setRunning(rc === 0)).catch(() => setRunning(false));
  }, [applied]);

  const setDraft = useCallback((d: ConnectionDraft) => setDraftState(d), []);
  const revert = useCallback(() => {
    if (applied) setDraftState({ targetText: applied.targetText, protocolKind: applied.protocolKind });
  }, [applied]);
  const apply = useCallback(async (override?: ConnectionDraft) => {
    const draft = override ?? draftState;
    const target = parseTarget(draft.targetText);
    if (!target) return "invalid-target";
    const team = target.kind === "team" ? target.team : 0;
    const manualIp = target.kind === "manual" ? target.ip : null;
    const next: AppliedConnection = { ...draft, team, manualIp };
    const rc = await core.configure(team, manualIp, draft.protocolKind);
    if (rc !== 0) return `configure-${rc}`;
    const started = await core.start();
    if (started !== 0) return `start-${started}`;
    await core.refresh();
    setRunning(true);
    setApplied(next);
    localStorage.setItem(STORAGE_KEY, JSON.stringify(next));
    return null;
  }, [draftState]);

  return { draft: draftState, setDraft, applied, running, apply, revert };
}
