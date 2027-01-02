import { useEffect, useRef, useState, type KeyboardEvent as ReactKeyboardEvent, type PointerEvent as ReactPointerEvent } from "react";
import { t, registerTranslations } from "../i18n";
import { core, type PracticePreset } from "../core";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { Segmented } from "../components/Segmented";
import type { PageProps } from "./types";
import {
  applyPreset, configurationDragging, durationCardValues, editingBoundaries, layout, loadTiming, practiceClock, presetForYear,
  saveTiming, sequencerConfig, totalDuration, visibleTimelineClocks,
  type TimingBoundary, type TimingConfiguration,
} from "./practiceTimeline";
import "./Operation.css";

registerTranslations({
  "驾驶模式": "Drive Mode", "遥控": "Teleop", "自动": "Autonomous", "测试": "Test", "联盟站位": "Alliance Station",
  "用手柄直接控制机器人": "Drive the robot directly with joysticks",
  "运行机器人预设的自动程序": "Run the robot's pre-programmed autonomous",
  "调试机器人程序中的测试功能": "Debug test routines in robot code",
  "蓝方": "Blue Alliance", "红方": "Red Alliance", "红 1": "Red 1", "红 2": "Red 2", "红 3": "Red 3",
  "蓝 1": "Blue 1", "蓝 2": "Blue 2", "蓝 3": "Blue 3", "机器人维护": "Robot Maintenance",
  "重启会中断控制。请先确认机器人已失能。": "Restarting interrupts control. Make sure the robot is disabled first.",
  "重启机器人程序": "Restart Robot Program", "重启控制器": "Restart Controller", "练习赛": "Practice Match",
  "开始练习赛": "Start Practice Match", "停止练习（A-Stop）": "Stop Practice (A-Stop)", "自动阶段": "Autonomous",
  "比赛时间线": "Match Timeline", "应用官方时序": "Apply Official Timing", "确认重启机器人控制器？": "Restart the robot controller?",
  "机器人将暂时断开连接。请确认当前已失能。": "The robot will disconnect temporarily. Make sure it is disabled first.",
  "确认重启机器人程序？": "Restart the robot program?", "重启程序": "Restart Program",
  "重启会中断当前程序。请先确认机器人已失能。": "Restarting interrupts the running program. Make sure the robot is disabled first.",
  "取消": "Cancel", "准备时间": "Preparation Time", "%d 秒": "%d s", "开始前等待": "Pre-match Wait", "过渡": "Transition",
  "拖动调整 %@ 与 %@ 的时长": "Drag to adjust the lengths of %@ and %@", "左右拖动，松开后保存": "Drag left or right; released changes are saved",
  "操作被拒绝：请确认机器人已连接且处于失能状态。": "Request refused: make sure the robot is connected and disabled.",
  "维护命令发送失败，请重试。": "Failed to send maintenance request. Try again.",
});

// NIMode raw values (DSCore): teleoperated = 0, test = 1, autonomous = 2. UI order follows OperationView.
const MODES = [
  { mode: 0, title: "遥控", detail: "用手柄直接控制机器人", symbol: "gamecontroller" },
  { mode: 2, title: "自动", detail: "运行机器人预设的自动程序", symbol: "point.topleft.down.to.point.bottomright.curvepath", slotHeight: 23.5 },
  { mode: 1, title: "测试", detail: "调试机器人程序中的测试功能", symbol: "wrench.and.screwdriver" },
];

// AllianceStation raw order: red1..red3 = 0..2, blue1..blue3 = 3..5.
const RED = ["红 1", "红 2", "红 3"];
const BLUE = ["蓝 1", "蓝 2", "蓝 3"];

/** OperationView's PracticePhase.displayName. */
const PHASE_NAMES: Record<string, string> = {
  idle: "待机", delayBeforeAuto: "准备自动阶段", autonomous: "自动阶段", delayBeforeTeleop: "准备遥控阶段",
  teleoperated: "遥控阶段", transitionShift: "Transition Shift", allianceShift1: "Alliance Shift 1", allianceShift2: "Alliance Shift 2",
  allianceShift3: "Alliance Shift 3", allianceShift4: "Alliance Shift 4", endgame: "Endgame", finished: "练习已结束",
};

function phaseName(phase: string): string {
  const name = PHASE_NAMES[phase];
  return name ? t(name) : phase;
}

const MATCH = {
  startDelay: { title: "开始前等待", color: "#b9bec4", text: "#131f25" },
  autonomous: { title: "自动阶段", color: "#131f25", text: "#ffffff" },
  autoToTeleop: { title: "过渡", color: "#b9becc", text: "#131f25" },
  transitionShift: { title: "Transition Shift", color: "#f2d14b", text: "#131f25" },
  allianceShift1: { title: "Shift 1", color: "#007bc0", text: "#ffffff" },
  allianceShift2: { title: "Shift 2", color: "#c81623", text: "#ffffff" },
  allianceShift3: { title: "Shift 3", color: "#007bc0", text: "#ffffff" },
  allianceShift4: { title: "Shift 4", color: "#c81623", text: "#ffffff" },
  endgame: { title: "Endgame", color: "#f2d14b", text: "#131f25" },
  teleoperated: { title: "Teleop", color: "#007bc0", text: "#ffffff" },
};

function percent(fraction: number): string { return `${fraction * 100}%`; }

/** PracticeMatchTimeline: preparation slider, total clock, proportional track with draggable boundaries. */
function MatchTimeline({ timing, onChange }: { timing: TimingConfiguration; onChange: (next: TimingConfiguration) => void }) {
  const [drag, setDrag] = useState<{ boundary: TimingBoundary; startX: number; initial: TimingConfiguration; current: TimingConfiguration } | null>(null);
  const [hovered, setHovered] = useState<string | null>(null);
  const [trackWidth, setTrackWidth] = useState<number>(800);
  const trackRef = useRef<HTMLDivElement>(null);
  const shown = drag?.current ?? timing;
  const trackLayout = layout(shown, 1);
  const boundaries = editingBoundaries(shown);
  const total = totalDuration(shown);

  useEffect(() => {
    const el = trackRef.current;
    if (!el) return;
    const measure = () => {
      const w = el.getBoundingClientRect().width;
      if (w > 0) setTrackWidth(w);
    };
    measure();
    if (typeof ResizeObserver === "function") {
      const observer = new ResizeObserver(measure);
      observer.observe(el);
      return () => observer.disconnect();
    }
    return undefined;
  }, []);

  const beginDrag = (boundary: TimingBoundary) => (event: ReactPointerEvent<HTMLDivElement>) => {
    event.currentTarget.setPointerCapture(event.pointerId);
    setDrag({ boundary, startX: event.clientX, initial: timing, current: timing });
  };
  const moveDrag = (boundary: TimingBoundary) => (event: ReactPointerEvent<HTMLDivElement>) => {
    if (!drag || drag.boundary.left !== boundary.left || drag.boundary.right !== boundary.right) return;
    const width = trackRef.current?.getBoundingClientRect().width || trackWidth;
    const secondsPerPoint = width > 0 ? totalDuration(drag.initial) / width : 0;
    const delta = configurationDragging(drag.initial, boundary, (event.clientX - drag.startX) * secondsPerPoint);
    setDrag({ ...drag, current: delta });
  };
  const endDrag = () => {
    if (drag) onChange(drag.current);
    setDrag(null);
    setHovered(null);
  };
  const handleKeyDown = (boundary: TimingBoundary) => (event: ReactKeyboardEvent<HTMLDivElement>) => {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    event.preventDefault();
    const step = event.shiftKey ? 5 : 1;
    const delta = event.key === "ArrowRight" ? step : -step;
    onChange(configurationDragging(timing, boundary, delta));
  };

  // Align 1:1 with SwiftUI PracticeTimelineClockLayout: hide narrow (< 42px) intermediate clocks
  // while always preserving 0:00, non-colliding clocks, total duration, and segment hover tooltips.
  const pixelLayout = layout(shown, trackWidth);
  const visibleClocks = visibleTimelineClocks(pixelLayout);

  return (
    <div className="timeline">
      <div className="timeline-head">
        <div className="prep">
          <div className="prep-row"><span>{t("准备时间")}</span><span className="grow" /><span className="tabular">{t("%d 秒").replace("%d", String(Math.round(timing.startDelay)))}</span></div>
          <input className="prep-slider" type="range" min={0} max={30} step={1} value={timing.startDelay} aria-label={t("准备时间")}
            onChange={(e) => onChange({ ...timing, startDelay: Number(e.target.value) })} />
        </div>
        <span className="grow" />
        <span className="fs20 w-semibold tabular timeline-total">{practiceClock(total)}</span>
      </div>
      <div className="timeline-body">
        <div className="timeline-track" ref={trackRef}>
          {trackLayout.items.map((item) => {
            const presentation = MATCH[item.segment.kind];
            const segPx = item.width * trackWidth;
            const compactSecondsOnly = item.segment.duration <= 3 || segPx < 48;
            const veryNarrow = segPx < 22;
            const secs = Math.round(item.segment.duration);
            const clockRange = `${practiceClock(item.segment.start)}–${practiceClock(item.segment.start + item.segment.duration)}`;
            return (
              <div key={item.segment.kind} className="timeline-segment" title={`${t(presentation.title)} ${t("%d 秒").replace("%d", String(secs))} (${clockRange})`}
                style={{ left: percent(item.x), width: percent(item.width), background: presentation.color, color: presentation.text }}>
                {veryNarrow ? (
                  <span className="timeline-seconds">{secs}</span>
                ) : compactSecondsOnly ? (
                  <span className="timeline-seconds">{secs}s</span>
                ) : (
                  <span className="timeline-label"><span className="timeline-title">{t(presentation.title)}</span><span className="timeline-seconds">{t("%d 秒").replace("%d", String(secs))}</span></span>
                )}
              </div>
            );
          })}
          {boundaries.map((boundary) => {
            const rawX = total > 0 ? boundary.offset / total : 0;
            const x = Math.min(Math.max(rawX, 0), 1);
            const active = hovered === boundaryKey(boundary) || drag?.boundary.left === boundary.left;
            return (
              <div key={boundaryKey(boundary)} className={`timeline-handle${active ? " active" : ""}`}
                style={{ left: `calc(${percent(x)} - 7px)`, width: "14px" }}
                role="slider" tabIndex={0} aria-orientation="horizontal"
                aria-valuemin={0} aria-valuemax={Math.round(total)} aria-valuenow={Math.round(boundary.offset)}
                aria-label={t("拖动调整 %@ 与 %@ 的时长").replace("%@", t(MATCH[boundary.left].title)).replace("%@", t(MATCH[boundary.right].title))}
                onKeyDown={handleKeyDown(boundary)}
                onPointerDown={beginDrag(boundary)} onPointerMove={moveDrag(boundary)} onPointerUp={endDrag} onPointerCancel={endDrag}
                onPointerEnter={() => setHovered(boundaryKey(boundary))} onPointerLeave={() => setHovered(null)}>
                <span className="timeline-handle-line" />
                {active ? <span className="timeline-handle-knob" /> : null}
              </div>
            );
          })}
        </div>
        <div className="timeline-clocks">
          {visibleClocks.map((clock) => (
            <div
              key={clock.id}
              className="timeline-clock"
              data-clock-kind={clock.kind}
              style={clock.kind === "segment"
                ? { left: percent(clock.x / trackWidth), width: percent(clock.width / trackWidth) }
                : undefined}
            >
              <span>{clock.startText}</span>
              {clock.endText ? <span>{clock.endText}</span> : null}
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}

function boundaryKey(boundary: TimingBoundary): string { return `${boundary.left}-${boundary.right}`; }

/** 执行维护请求并返回用户可见错误文案；成功返回 null，不静默吞错。 */
export async function executeMaintenanceRequest(kind: "restart" | "reboot"): Promise<string | null> {
  try {
    const rc = await core.request(kind === "reboot", kind === "restart");
    if (rc === 0) return null;
    if (rc === -3) return t("操作被拒绝：请确认机器人已连接且处于失能状态。");
    console.error(`core_request(${kind}) failed with code ${rc}`);
    return t("维护命令发送失败，请重试。");
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.error(`core_request(${kind}) rejected: ${detail}`);
    return t("维护命令发送失败，请重试。");
  }
}

/** Drive page — port of OperationView. */
export function OperationPage({ status, derived, onNavigate }: PageProps) {
  const [confirm, setConfirm] = useState<"restart" | "reboot" | null>(null);
  const [maintenanceError, setMaintenanceError] = useState<string | null>(null);
  const [timing, setTiming] = useState<TimingConfiguration>(loadTiming);
  const [preset, setPreset] = useState<PracticePreset | undefined>(undefined);
  const confirmCancelRef = useRef<HTMLButtonElement>(null);
  const confirmActionRef = useRef<HTMLButtonElement>(null);
  useEffect(() => { presetForYear(timing.seasonYear).then(setPreset).catch(() => undefined); }, [timing.seasonYear]);
  useEffect(() => {
    if (!confirm || typeof window === "undefined" || typeof window.addEventListener !== "function") return;
    const prevFocused = typeof document !== "undefined" ? (document.activeElement as HTMLElement | null) : null;
    confirmCancelRef.current?.focus();
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        setConfirm(null);
      } else if (event.key === "Tab") {
        const focusables = [confirmCancelRef.current, confirmActionRef.current].filter(
          (el): el is HTMLButtonElement => Boolean(el && !el.disabled),
        );
        if (focusables.length === 0) return;
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        if (event.shiftKey && document.activeElement === first) {
          event.preventDefault();
          last.focus();
        } else if (!event.shiftKey && document.activeElement === last) {
          event.preventDefault();
          first.focus();
        }
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      prevFocused?.focus?.();
    };
  }, [confirm]);
  const updateTiming = (next: TimingConfiguration) => { setTiming(next); saveTiming(next); };

  const send = (action: () => Promise<number>) => { action().catch(() => undefined); };
  const practice = status.practice;
  const practiceActive = practice.active && practice.phase !== "idle" && practice.phase !== "finished";
  const maintenanceDisabled = !derived.connected || derived.configLocked;
  const roomLockTitle = derived.roomControlsLocked ? t("联机赛进行中（或武装倒数中），相关控制已锁定。") : undefined;
  const cards = durationCardValues(timing);

  return (
    <div className="scroll-page operation">
      {derived.roomControlsLocked ? (
        <div className="room-lock-banner hairline" role="status" data-testid="operation-room-lock">
          <span className="with-symbol callout w-medium">
            <Symbol name="lock.fill" size={12} />
            <span>{t("联机赛进行中，模式、站位与维护操作已锁定。")}</span>
          </span>
          <span className="grow" />
          {onNavigate ? (
            <button type="button" className="btn" data-testid="operation-open-room" onClick={() => onNavigate("room")}>
              {t("前往联机练习赛")}
            </button>
          ) : null}
        </div>
      ) : null}
      <div className="op-columns">
        <div className="op-column" data-testid="operation-left-column">
          <Panel title={t("驾驶模式")} className="op-panel-fill">
            <div className={derived.configLocked ? "mode-rows is-disabled" : "mode-rows"} title={roomLockTitle}>
              {MODES.map((m) => {
                const selected = status.mode === m.mode;
                return (
                  <button key={m.mode} type="button" className="mode-row" data-testid={`mode-${m.mode}`} aria-pressed={selected} disabled={derived.configLocked}
                    title={roomLockTitle ?? t(m.detail)}
                    onClick={() => send(() => core.setControl(false, false, m.mode, status.alliance))}>
                    <span className="mode-symbol" style={m.slotHeight ? { height: m.slotHeight } : undefined}><Symbol name={m.symbol} size={19} /></span>
                    <span className="mode-title">{t(m.title)}</span>
                    <span className="mode-check"><Symbol name={selected ? "checkmark.circle.fill" : "circle"} size={13} /></span>
                  </button>
                );
              })}
            </div>
          </Panel>
          <Panel title={t("联盟站位")}>
            <div className="alliance-groups">
              <div className="alliance-group blue">
                <span className="alliance-title fs12 w-semibold">{t("蓝方")}</span>
                <Segmented label={t("蓝方")} color="var(--alliance-blue)" value={status.alliance} disabled={derived.configLocked}
                  options={BLUE.map((label, i) => ({ value: i + 3, label: t(label) }))}
                  onChange={(alliance) => send(() => core.setControl(false, false, status.mode, alliance))} />
              </div>
              <div className="alliance-group red">
                <span className="alliance-title fs12 w-semibold">{t("红方")}</span>
                <Segmented label={t("红方")} color="var(--alliance-red)" value={status.alliance} disabled={derived.configLocked}
                  options={RED.map((label, i) => ({ value: i, label: t(label) }))}
                  onChange={(alliance) => send(() => core.setControl(false, false, status.mode, alliance))} />
              </div>
            </div>
          </Panel>
        </div>
        <div className="op-column" data-testid="operation-right-column">
          <Panel title={t("练习赛")} className="op-panel-fill">
            <div className="practice-cards">
              <div className="practice-card navy"><span className="card-title">{t("自动阶段")}</span><span className="card-clock">{practiceClock(cards.auto)}</span></div>
              <div className="practice-card blue"><span className="card-title">Teleop</span><span className="card-clock">{practiceClock(cards.teleop)}</span></div>
            </div>
            {!practiceActive && !status.enabled && !derived.canStartPractice && derived.practiceExplanation ? (
              <div className="practice-notice callout secondary" data-testid="practice-refusal">
                <span>{derived.practiceExplanation}</span>
                {status.practiceRefusal === "globalStopUnavailable" && onNavigate ? (
                  <button type="button" className="btn" onClick={() => onNavigate("permissions")}>{t("权限与帮助")}</button>
                ) : null}
                {(status.practiceRefusal === "roomReady" || status.practiceRefusal === "roomMatchActive") && onNavigate ? (
                  <button type="button" className="btn" data-testid="practice-open-room" onClick={() => onNavigate("room")}>{t("前往联机练习赛")}</button>
                ) : null}
              </div>
            ) : null}
            {practice.phase !== "idle" ? (
              <div className="practice-live">
                <div className="practice-live-row"><span>{phaseName(practice.phase)}</span><span className="grow" /><span className="tabular">{practice.remaining.toFixed(1)} s</span></div>
                <div className="progress" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(practice.progress * 100)}>
                  <div className="progress-track"><div className={practice.progress > 0 ? "progress-fill" : "progress-fill zero"} style={{ width: `${Math.max(0, Math.min(1, practice.progress)) * 100}%` }} /></div>
                </div>
              </div>
            ) : null}
            {practiceActive ? (
              <button type="button" className="btn danger-text a-stop" onClick={() => send(() => core.practiceStop())}>
                <Symbol name="stop.fill" size={12} weight="medium" />{t("停止练习（A-Stop）")}
              </button>
            ) : (
              <button type="button" className="btn start-practice" data-testid="start-practice" disabled={!derived.canStartPractice}
                title={derived.canStartPractice ? t("开始练习赛") : derived.practiceExplanation}
                onClick={() => send(() => core.practiceStart(sequencerConfig(timing, preset)))}>
                <Symbol name="play.circle" size={12} weight="medium" />{t("开始练习赛")}
              </button>
            )}
          </Panel>
          <Panel title={t("机器人维护")} subtitle={t("重启会中断控制。请先确认机器人已失能。")}>
            <div className="maintenance-actions">
              <button type="button" className="btn" data-testid="restart-code" disabled={maintenanceDisabled} title={roomLockTitle} onClick={() => { setMaintenanceError(null); setConfirm("restart"); }}>
                <Symbol name="arrow.clockwise" size={12} weight="medium" />{t("重启机器人程序")}
              </button>
              <button type="button" className="btn" data-testid="reboot-controller" disabled={maintenanceDisabled} title={roomLockTitle} onClick={() => { setMaintenanceError(null); setConfirm("reboot"); }}>
                <Symbol name="power" size={12} weight="medium" />{t("重启控制器")}
              </button>
            </div>
            {maintenanceError ? (
              <div className="maintenance-error callout" role="alert" data-testid="maintenance-error">
                {maintenanceError}
              </div>
            ) : null}
          </Panel>
        </div>
      </div>
      <Panel title={t("比赛时间线")} trailing={
        <button type="button" className="btn" onClick={() => updateTiming(applyPreset(timing, preset))}>{t("应用官方时序")}</button>
      }>
        <MatchTimeline timing={timing} onChange={updateTiming} />
      </Panel>
      {confirm ? (
        <div className="confirm-backdrop" role="presentation" onClick={() => setConfirm(null)}>
          <div className="confirm" role="dialog" aria-modal="true" onClick={(e) => e.stopPropagation()}>
            <h2>{confirm === "restart" ? t("确认重启机器人程序？") : t("确认重启机器人控制器？")}</h2>
            <p>{confirm === "restart" ? t("重启会中断当前程序。请先确认机器人已失能。") : t("机器人将暂时断开连接。请确认当前已失能。")}</p>
            <div className="actions">
              <button type="button" ref={confirmCancelRef} className="btn" onClick={() => setConfirm(null)}>{t("取消")}</button>
              <button type="button" ref={confirmActionRef} className="btn tinted danger" data-testid="confirm-maintenance" disabled={maintenanceDisabled} onClick={() => {
                const action = confirm;
                setConfirm(null);
                if (!maintenanceDisabled && action) {
                  executeMaintenanceRequest(action).then(setMaintenanceError);
                }
              }}>
                {confirm === "restart" ? t("重启程序") : t("重启控制器")}
              </button>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}

