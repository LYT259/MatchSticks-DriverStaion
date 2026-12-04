import { useEffect, useRef, useState } from "react";
import { core, type CoreStatus } from "./core";

const MODES = ["Teleop", "Autonomous", "Test"] as const;
const ALLIANCE = ["Red 1", "Red 2", "Red 3", "Blue 1", "Blue 2", "Blue 3"] as const;

const initialStatus: CoreStatus = {
  commState: "idle", host: null, enabled: false, estopLatched: false, mode: 0, alliance: 0,
  enableRefused: null, watchdogTripped: false, autoDisabledReason: null, lossPercent: null,
  rttMillis: null, txCount: null, rxCount: null, batteryVoltage: null, ramUsedBytes: null,
  ramTotalBytes: null, diskFreeBytes: null, watchdogFed: null, cpuCores: [],
  canUtilizationPercent: null, canBusOffCount: null, canTxFullCount: null, robot: {}, opModes: [],
  logs: [], logSeq: 0,
};

export default function App() {
  const [status, setStatus] = useState<CoreStatus>(initialStatus);
  const [team, setTeam] = useState("0");
  const [manualIp, setManualIp] = useState("127.0.0.1");
  const [protocol, setProtocol] = useState(0);
  const [running, setRunning] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const logRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const promise = core.onStatus(setStatus);
    return () => { promise.then((unlisten) => unlisten()); };
  }, []);

  useEffect(() => {
    const pane = logRef.current;
    if (pane) pane.scrollTop = pane.scrollHeight;
  }, [status.logSeq]);

  const guard = async (action: () => Promise<number>, label: string) => {
    try { const rc = await action(); if (rc !== 0) setError(`${label}: code ${rc}`); else setError(null); }
    catch (e) { setError(`${label}: ${String(e)}`); }
  };

  const connected = status.commState === "connected";
  const battery = status.batteryVoltage === null ? "--" : status.batteryVoltage.toFixed(2);

  return (
    <main className="app">
      <header className="bar">
        <span className={`lamp ${connected ? "ok" : status.commState === "searching" ? "warn" : ""}`} />
        <span className="title">MatchSticks Driver Station</span>
        <span className="spacer" />
        <span className={status.estopLatched ? "estop" : ""}>{status.estopLatched ? "E-STOP" : connected ? `Connected ${status.host ?? ""}` : status.commState === "searching" ? "Searching…" : "Not connected"}</span>
        <span>Battery {battery} V</span>
        <span>Loss {status.lossPercent === null ? "--" : status.lossPercent.toFixed(1)}%</span>
        <span>Tx {status.txCount ?? "--"} / Rx {status.rxCount ?? "--"}</span>
        {status.watchdogTripped && <span className="estop">WATCHDOG</span>}
        {status.autoDisabledReason && <span className="warn">Auto disabled: {status.autoDisabledReason}</span>}
      </header>

      <section className="panel">
        <h2>Connection</h2>
        <label>Team <input value={team} onChange={(e) => setTeam(e.target.value)} /></label>
        <label>Manual IP <input value={manualIp} onChange={(e) => setManualIp(e.target.value)} /></label>
        <label>Robot
          <select value={protocol} onChange={(e) => setProtocol(Number(e.target.value))}>
            <option value={0}>roboRIO (NI)</option>
            <option value={1}>SystemCore (MRC)</option>
          </select>
        </label>
        <button onClick={() => guard(async () => { const rc = await core.configure(Number(team), manualIp || null, protocol); if (rc === 0) { const s = await core.start(); setRunning(s === 0); return s; } return rc; }, "start")}>Start</button>
        <button onClick={() => guard(async () => { const rc = await core.stop(); setRunning(false); return rc; }, "stop")}>Stop</button>
        <span className="muted">{running ? "control loop running" : "stopped"}</span>
      </section>

      <section className="panel safety">
        <button className="enable" disabled={!connected || status.estopLatched} onClick={() => guard(() => core.setControl(true, false, status.mode, status.alliance), "enable")}>Enable</button>
        <button className="disable" onClick={() => guard(() => core.setControl(false, false, status.mode, status.alliance), "disable")}>Disable</button>
        <button className="estop" onClick={() => guard(() => core.setControl(false, true, status.mode, status.alliance), "E-Stop")}>E-STOP</button>
        <button onClick={() => guard(() => core.clearEstop(), "E-Stop reset")} disabled={!status.estopLatched}>E-Stop reset</button>
        <span className={status.enabled ? "enabled" : "muted"}>{status.enabled ? "ENABLED" : "Disabled"}</span>
        {status.enableRefused && <span className="warn">Enable refused: {status.enableRefused}</span>}
      </section>

      <section className="panel">
        <h2>Mode &amp; alliance</h2>
        {MODES.map((m, i) => (
          <label key={m}><input type="radio" name="mode" checked={status.mode === i} onChange={() => guard(() => core.setControl(status.enabled, false, i, status.alliance), "mode")} />{m}</label>
        ))}
        <select value={status.alliance} onChange={(e) => guard(() => core.setControl(status.enabled, false, status.mode, Number(e.target.value)), "alliance")}>
          {ALLIANCE.map((a, i) => <option key={a} value={i}>{a}</option>)}
        </select>
      </section>

      <section className="panel">
        <h2>Robot</h2>
        <span>Code {status.robot.hasRobotCode ? "✓" : "—"}</span>
        <span>Robot E-Stop {status.robot.estop ? "LATCHED" : "clear"}</span>
        <span>Brownout {status.robot.brownout ? "YES" : "no"}</span>
        <span>CAN {status.canUtilizationPercent === null ? "--" : status.canUtilizationPercent.toFixed(1)}%</span>
        <span>RAM {status.ramUsedBytes === null ? "--" : `${(status.ramUsedBytes / 1048576).toFixed(0)} / ${(status.ramTotalBytes ?? 0) / 1048576 | 0} MB`}</span>
      </section>

      {error && <div className="error">{error}</div>}
      <section className="panel log"><h2>Log</h2><div ref={logRef}>{status.logs.map((line, i) => <div key={i}>{line}</div>)}</div></section>
    </main>
  );
}
