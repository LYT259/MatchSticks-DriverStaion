// Local host monitoring IPC, sanitization, and polling state (Issue #281).
// Strictly isolated from robot telemetry (`CoreStatus.host`, `CoreStatus.cpuCores`, etc.).
import { invoke } from "@tauri-apps/api/core";
import { useEffect, useState } from "react";
import { isReferenceMode } from "./reference";

export type HostMonitorStatus = "available" | "unavailable" | "error";

export interface HostProcessMemorySample {
  status: HostMonitorStatus;
  residentBytes: number | null;
  reason?: string | null;
}

export interface HostNetworkInterface {
  name: string;
  isUp: boolean;
  isRunning: boolean;
  ipv4: string[];
  ipv6: string[];
}

export interface HostNetworkSample {
  status: HostMonitorStatus;
  interfaces: HostNetworkInterface[];
  reason?: string | null;
}

export interface HostMonitorSnapshot {
  platform: string;
  processMemory: HostProcessMemorySample;
  network: HostNetworkSample;
}

export interface HostMonitorState {
  snapshot: HostMonitorSnapshot | null;
  failed: boolean;
}

export const HOST_MONITOR_POLL_MS = 3000;

export const unavailableHostMonitorSnapshot: HostMonitorSnapshot = {
  platform: "unknown",
  processMemory: { status: "unavailable", residentBytes: null, reason: "noSampler" },
  network: { status: "unavailable", interfaces: [], reason: "noSampler" },
};

/** Only positive finite byte counts are valid for a live process RSS reading; 0/NaN/negative are rejected. */
export function sanitizeProcessMemoryBytes(bytes: number | null | undefined): number | null {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) return null;
  return Math.floor(bytes);
}

/** Formats process resident memory in binary MB/GB (1024-based), matching native memory displays. */
export function formatHostMemoryBytes(bytes: number | null | undefined): string | null {
  const clean = sanitizeProcessMemoryBytes(bytes);
  if (clean == null) return null;
  const mib = clean / (1024 * 1024);
  if (mib >= 1024) {
    return `${(mib / 1024).toFixed(2)} GB`;
  }
  if (mib >= 10) {
    return `${Math.round(mib)} MB`;
  }
  return `${mib.toFixed(1)} MB`;
}

function isValidStatus(value: unknown): value is HostMonitorStatus {
  return value === "available" || value === "unavailable" || value === "error";
}

function sanitizeStringList(list: unknown): string[] {
  if (!Array.isArray(list)) return [];
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of list) {
    if (typeof item !== "string") continue;
    const trimmed = item.trim();
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    out.push(trimmed);
  }
  return out;
}

export function sanitizeHostNetworkInterfaces(interfaces: unknown): HostNetworkInterface[] {
  if (!Array.isArray(interfaces)) return [];
  const out: HostNetworkInterface[] = [];
  for (const raw of interfaces) {
    if (!raw || typeof raw !== "object") continue;
    const candidate = raw as Record<string, unknown>;
    if (typeof candidate.name !== "string") continue;
    const name = candidate.name.trim();
    if (!name) continue;
    const ipv4 = sanitizeStringList(candidate.ipv4);
    const ipv6 = sanitizeStringList(candidate.ipv6);
    if (ipv4.length === 0 && ipv6.length === 0) continue;
    out.push({
      name,
      isUp: candidate.isUp !== false,
      isRunning: Boolean(candidate.isRunning),
      ipv4,
      ipv6,
    });
  }
  return out;
}

/** Validates and normalizes a raw IPC snapshot payload; returns null if malformed. */
export function parseHostMonitorSnapshot(raw: unknown): HostMonitorSnapshot | null {
  if (!raw || typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  const procRaw = obj.processMemory as Record<string, unknown> | undefined;
  const netRaw = obj.network as Record<string, unknown> | undefined;
  if (!procRaw || typeof procRaw !== "object" || !isValidStatus(procRaw.status)) return null;
  if (!netRaw || typeof netRaw !== "object" || !isValidStatus(netRaw.status)) return null;

  const residentBytes = procRaw.status === "available"
    ? sanitizeProcessMemoryBytes(procRaw.residentBytes as number | null | undefined)
    : null;
  const processMemory: HostProcessMemorySample = {
    status: procRaw.status === "available" && residentBytes == null ? "error" : procRaw.status,
    residentBytes,
    reason: typeof procRaw.reason === "string" ? procRaw.reason : null,
  };

  const network: HostNetworkSample = {
    status: netRaw.status,
    interfaces: netRaw.status === "available" ? sanitizeHostNetworkInterfaces(netRaw.interfaces) : [],
    reason: typeof netRaw.reason === "string" ? netRaw.reason : null,
  };

  return {
    platform: typeof obj.platform === "string" && obj.platform.trim() ? obj.platform.trim() : "unknown",
    processMemory,
    network,
  };
}

/** Pure state transition for host monitor polling: clears stale snapshot on failure and restores on recovery. */
export function reduceHostMonitorSample(
  result: { ok: true; snapshot: HostMonitorSnapshot } | { ok: false },
): HostMonitorState {
  if (result.ok) {
    return { snapshot: result.snapshot, failed: false };
  }
  return { snapshot: null, failed: true };
}

function hasTauriInternals(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function fetchHostMonitorSnapshot(
  invoker: (cmd: string) => Promise<unknown> = (cmd) => invoke(cmd),
): Promise<HostMonitorSnapshot> {
  const raw = await invoker("host_monitor_snapshot");
  const parsed = parseHostMonitorSnapshot(raw);
  if (!parsed) {
    throw new Error("Malformed host_monitor_snapshot payload");
  }
  return parsed;
}

/** Polls the Tauri host for real local process memory and local network interfaces. */
export function useHostMonitor(enabled: boolean): HostMonitorState {
  const [state, setState] = useState<HostMonitorState>({ snapshot: null, failed: false });

  useEffect(() => {
    if (!enabled || isReferenceMode() || !hasTauriInternals()) {
      return;
    }
    let cancelled = false;
    const poll = async () => {
      try {
        const snapshot = await fetchHostMonitorSnapshot();
        if (!cancelled) {
          setState(reduceHostMonitorSample({ ok: true, snapshot }));
        }
      } catch {
        if (!cancelled) {
          setState(reduceHostMonitorSample({ ok: false }));
        }
      }
    };
    void poll();
    const timer = window.setInterval(() => {
      void poll();
    }, HOST_MONITOR_POLL_MS);
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [enabled]);

  return state;
}
