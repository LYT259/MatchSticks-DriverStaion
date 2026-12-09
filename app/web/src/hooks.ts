import { useEffect, useRef, useState } from "react";
import { core, type CoreStatus } from "./core";
import { idleRoomStatus } from "./room";
import { isReferenceMode } from "./reference";

// The Rust pump has not emitted anything yet; this is a neutral, fail-closed status.
export const idleStatus: CoreStatus = {
  team: 0, commState: "idle", host: null, enabled: false, estopLatched: false, mode: 0, alliance: 0,
  enableRefused: null, watchdogTripped: false, autoDisabledReason: null, lossPercent: null,
  rttMillis: null, txCount: null, rxCount: null, batteryVoltage: null, ramUsedBytes: null,
  ramTotalBytes: null, diskFreeBytes: null, watchdogFed: null, cpuCores: [],
  canUtilizationPercent: null, canBusOffCount: null, canTxFullCount: null, robot: {}, opModes: [],
  joystickCount: 0, practice: { active: false, phase: "idle", phaseName: "", remaining: 0, progress: 0 }, events: [], logs: [], logSeq: 0,
  remoteEstopReported: false, watchdogHealthy: true, globalStopReady: false, globalStopState: "notReported",
  stopGateExempt: false, probeSession: false, canEnable: false, enableRefusal: "notConnected",
  canStartPractice: false, practiceRefusal: "notConnected", configLocked: false, lifecycleMonitor: "unknown",
  heartbeatAgeMillis: null,
  room: idleRoomStatus,
};

export function useCoreStatus(): CoreStatus {
  const [status, setStatus] = useState<CoreStatus>(idleStatus);
  useEffect(() => {
    const subscription = core.onStatus(setStatus);
    return () => { subscription.then((unlisten) => unlisten()).catch(() => undefined); };
  }, []);
  return status;
}

/** Seconds since `active` last became true (0 while inactive). */
export function useElapsed(active: boolean): number {
  // Reference captures are static: the SwiftUI fixture enables with 0 s elapsed.
  const frozen = isReferenceMode();
  const [now, setNow] = useState(() => Date.now());
  const since = useRef<number | null>(null);
  useEffect(() => {
    if (active && since.current === null) since.current = Date.now();
    if (!active) since.current = null;
    if (!active) return;
    const id = window.setInterval(() => setNow(Date.now()), 100);
    return () => window.clearInterval(id);
  }, [active]);
  if (frozen || !active || since.current === null) return 0;
  return Math.max(0, (now - since.current) / 1000);
}

export function formatElapsed(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  const rest = seconds - minutes * 60;
  return `${String(minutes).padStart(2, "0")}:${rest.toFixed(1).padStart(4, "0")}`;
}
