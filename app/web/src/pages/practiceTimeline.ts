// Port of DSCore/PracticeTimeline.swift: season timing → proportional track layout, plus the
// editable boundaries. Pure functions; the SwiftUI timeline and the Tauri one share the same rules.
import { core, type PracticePreset } from "../core";

export type SegmentKind =
  | "startDelay" | "autonomous" | "autoToTeleop" | "transitionShift"
  | "allianceShift1" | "allianceShift2" | "allianceShift3" | "allianceShift4" | "endgame" | "teleoperated";

export interface TimingConfiguration {
  seasonYear: number;
  startDelay: number;
  autoTime: number;
  /** Auto → Teleop pause (both seasons; PracticeSequencer.delayTime). */
  delayTime: number;
  /** Single Teleop length for older seasons; 2026+ is transitionShift + 4 × allianceShift + endgame. */
  teleopTime: number;
  transitionShift: number;
  allianceShift: number;
  endgame: number;
}

export interface Segment { kind: SegmentKind; start: number; duration: number }
export interface LayoutItem { segment: Segment; x: number; width: number }
export interface Layout { items: LayoutItem[]; totalWidth: number; totalDuration: number }
export interface TimingBoundary { left: SegmentKind; right: SegmentKind; offset: number }
export interface TimelineClockLabel {
  id: string;
  kind: "segment" | "boundary-start" | "boundary-end";
  x: number;
  width: number;
  startText: string;
  endText?: string;
}

/** Shared narrow-segment clock visibility constants (1:1 parity with SwiftUI PracticeTimelineClockLayout). */
export const TIMELINE_CLOCK_MIN_SEGMENT_WIDTH = 42;
export const TIMELINE_CLOCK_LABEL_FOOTPRINT = 24;
export const TIMELINE_CLOCK_MIN_GAP = 4;

/** Pure clock visibility rule aligned 1:1 with SwiftUI PracticeTimelineClockLayout.labels(for:):
 *  hides intermediate segment clocks below 42px while keeping 0:00, non-colliding clocks, and total duration. */
export function visibleTimelineClocks(trackLayout: Layout): TimelineClockLabel[] {
  const { items, totalWidth } = trackLayout;
  if (items.length === 0 || !Number.isFinite(totalWidth) || totalWidth <= 0) return [];

  const first = items[0];
  const last = items[items.length - 1];
  const firstShowsSegment = first.width >= TIMELINE_CLOCK_MIN_SEGMENT_WIDTH;
  const lastShowsSegment = items.length > 1
    ? last.width >= TIMELINE_CLOCK_MIN_SEGMENT_WIDTH
    : firstShowsSegment;
  const needsTrailingAnchor = !lastShowsSegment
    && totalWidth >= TIMELINE_CLOCK_LABEL_FOOTPRINT * 2 + TIMELINE_CLOCK_MIN_GAP;
  const rightLimit = needsTrailingAnchor
    ? totalWidth - TIMELINE_CLOCK_LABEL_FOOTPRINT - TIMELINE_CLOCK_MIN_GAP
    : totalWidth;

  const result: TimelineClockLabel[] = [];
  let lastRight = -Infinity;
  let emittedLast = false;

  if (!firstShowsSegment) {
    result.push({
      id: "boundary-start",
      kind: "boundary-start",
      x: 0,
      width: TIMELINE_CLOCK_LABEL_FOOTPRINT,
      startText: practiceClock(first.segment.start),
    });
    lastRight = TIMELINE_CLOCK_LABEL_FOOTPRINT;
  }

  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    if (item.width < TIMELINE_CLOCK_MIN_SEGMENT_WIDTH) continue;
    const center = item.x + item.width / 2;
    const left = center - TIMELINE_CLOCK_LABEL_FOOTPRINT / 2;
    const right = center + TIMELINE_CLOCK_LABEL_FOOTPRINT / 2;
    if (left < lastRight + TIMELINE_CLOCK_MIN_GAP) continue;
    if (needsTrailingAnchor && right > rightLimit) continue;
    result.push({
      id: item.segment.kind,
      kind: "segment",
      x: item.x,
      width: item.width,
      startText: practiceClock(item.segment.start),
      endText: practiceClock(item.segment.start + item.segment.duration),
    });
    lastRight = right;
    if (i === items.length - 1) emittedLast = true;
  }

  if (needsTrailingAnchor || (!emittedLast && lastRight + TIMELINE_CLOCK_MIN_GAP + TIMELINE_CLOCK_LABEL_FOOTPRINT <= totalWidth)) {
    result.push({
      id: "boundary-end",
      kind: "boundary-end",
      x: Math.max(0, totalWidth - TIMELINE_CLOCK_LABEL_FOOTPRINT),
      width: TIMELINE_CLOCK_LABEL_FOOTPRINT,
      startText: practiceClock(last.segment.start + last.segment.duration),
    });
  }

  return result;
}

/** PracticeCountdownPlan.minimumStartDelay: below this the countdown cannot be announced in full. */
export const MINIMUM_START_DELAY = 5;

/** DSModel's practice defaults (before any preset is applied). */
export const DEFAULT_TIMING: TimingConfiguration = {
  seasonYear: 2026, startDelay: MINIMUM_START_DELAY, autoTime: 15, delayTime: 2, teleopTime: 135,
  transitionShift: 10, allianceShift: 25, endgame: 30,
};

const STORAGE_KEY = "matchsticks.driverStaion.practiceTiming";

export function loadTiming(): TimingConfiguration {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? { ...DEFAULT_TIMING, ...(JSON.parse(raw) as Partial<TimingConfiguration>) } : { ...DEFAULT_TIMING };
  } catch {
    return { ...DEFAULT_TIMING };
  }
}

export function saveTiming(configuration: TimingConfiguration): void {
  try { localStorage.setItem(STORAGE_KEY, JSON.stringify(configuration)); } catch { /* storage unavailable */ }
}

function sanitize(value: number): number { return Number.isFinite(value) ? Math.max(0, value) : 0; }

export function usesRebuiltTeleop(c: TimingConfiguration): boolean { return c.seasonYear >= 2026; }

export function teleopTotal(c: TimingConfiguration): number {
  return usesRebuiltTeleop(c) ? sanitize(c.transitionShift) + sanitize(c.allianceShift) * 4 + sanitize(c.endgame) : sanitize(c.teleopTime);
}

/** Start delay + Auto + pause + Teleop total. */
export function totalDuration(c: TimingConfiguration): number {
  return sanitize(c.startDelay) + sanitize(c.autoTime) + sanitize(c.delayTime) + teleopTotal(c);
}

/** Practice Match duration cards: raw Auto length and the Teleop total. */
export function durationCardValues(c: TimingConfiguration): { auto: number; teleop: number } {
  return { auto: c.autoTime, teleop: teleopTotal(c) };
}

/** m:ss clock shared by the cards and the timeline. */
export function practiceClock(seconds: number): string {
  const value = Math.round(seconds);
  return `${Math.trunc(value / 60)}:${String(value % 60).padStart(2, "0")}`;
}

/** Segments in sequencer order; only positive lengths. */
export function segments(c: TimingConfiguration): Segment[] {
  const result: Segment[] = [];
  let elapsed = 0;
  const append = (kind: SegmentKind, raw: number) => {
    const duration = sanitize(raw);
    if (duration <= 0) return;
    result.push({ kind, start: elapsed, duration });
    elapsed += duration;
  };
  append("startDelay", c.startDelay);
  append("autonomous", c.autoTime);
  append("autoToTeleop", c.delayTime);
  if (usesRebuiltTeleop(c)) {
    append("transitionShift", c.transitionShift);
    append("allianceShift1", c.allianceShift);
    append("allianceShift2", c.allianceShift);
    append("allianceShift3", c.allianceShift);
    append("allianceShift4", c.allianceShift);
    append("endgame", c.endgame);
  } else {
    append("teleoperated", c.teleopTime);
  }
  return result;
}

function clamp01(fraction: number): number { return Number.isFinite(fraction) ? Math.min(Math.max(fraction, 0), 1) : 0; }

/** Proportional layout: x = cumulative / total × width, width = own / total × width. */
export function layout(c: TimingConfiguration, totalWidth: number): Layout {
  const list = segments(c);
  const width = Number.isFinite(totalWidth) ? Math.max(0, totalWidth) : 0;
  const total = list.length ? Math.max(...list.map((s) => s.start + s.duration)) : 0;
  if (!Number.isFinite(total) || total <= 0 || list.length === 0) return { items: [], totalWidth: width, totalDuration: 0 };
  if (width <= 0) return { items: [], totalWidth: 0, totalDuration: total };
  const items = list.map((segment) => {
    const x = clamp01(segment.start / total) * width;
    const end = clamp01((segment.start + segment.duration) / total) * width;
    return { segment, x, width: Math.max(0, end - x) };
  });
  return { items, totalWidth: width, totalDuration: total };
}

/** Draggable boundaries between independent length fields (the four Alliance Shifts share one). */
export function editingBoundaries(c: TimingConfiguration): TimingBoundary[] {
  const start = sanitize(c.startDelay), auto = sanitize(c.autoTime), delay = sanitize(c.delayTime);
  const result: TimingBoundary[] = [
    { left: "startDelay", right: "autonomous", offset: start },
    { left: "autonomous", right: "autoToTeleop", offset: start + auto },
  ];
  if (usesRebuiltTeleop(c)) {
    const transition = sanitize(c.transitionShift), alliance = sanitize(c.allianceShift);
    result.push({ left: "autoToTeleop", right: "transitionShift", offset: start + auto + delay });
    result.push({ left: "transitionShift", right: "allianceShift1", offset: start + auto + delay + transition });
    result.push({ left: "allianceShift4", right: "endgame", offset: start + auto + delay + transition + alliance * 4 });
  } else {
    result.push({ left: "autoToTeleop", right: "teleoperated", offset: start + auto + delay });
  }
  return result;
}

type Field = "startDelay" | "autoTime" | "delayTime" | "teleopTime" | "transitionShift" | "allianceShift" | "endgame";

function adjusting(original: TimingConfiguration, left: Field, right: Field, leftRange: [number, number], rightRange: [number, number],
                   delta: number, leftToRightRatio = 1, normalizeLeft: (v: number) => number = (v) => v): TimingConfiguration {
  const oldLeft = original[left], oldRight = original[right];
  // The Alliance Shift field drives four segments; the ratio keeps the total length conserved.
  const lower = Math.max(leftRange[0] - oldLeft, (oldRight - rightRange[1]) / leftToRightRatio);
  const upper = Math.min(leftRange[1] - oldLeft, (oldRight - rightRange[0]) / leftToRightRatio);
  if (lower > upper) return original;
  const accepted = Math.min(Math.max(Math.round(delta), lower), upper);
  const candidate = oldLeft + accepted;
  const normalizedLeft = normalizeLeft(candidate);
  const normalizedRight = oldRight - (normalizedLeft - oldLeft) * leftToRightRatio;
  if ((normalizedLeft !== candidate && !(rightRange[0] <= normalizedRight && normalizedRight <= rightRange[1]))) return original;
  return { ...original, [left]: normalizedLeft, [right]: normalizedRight };
}

/** Dragging a boundary: what the left side gains the right side loses. */
export function configurationDragging(original: TimingConfiguration, boundary: TimingBoundary, deltaSeconds: number): TimingConfiguration {
  if (!Number.isFinite(deltaSeconds)) return original;
  const key = `${boundary.left}-${boundary.right}`;
  switch (key) {
    case "startDelay-autonomous":
      return adjusting(original, "startDelay", "autoTime", [0, 30], [1, 60], deltaSeconds, 1,
        (v) => (v > 0 && v < MINIMUM_START_DELAY ? MINIMUM_START_DELAY : v));
    case "autonomous-autoToTeleop":
      return adjusting(original, "autoTime", "delayTime", [1, 60], [0, 30], deltaSeconds);
    case "autoToTeleop-transitionShift":
      return adjusting(original, "delayTime", "transitionShift", [0, 30], [0, 60], deltaSeconds);
    case "autoToTeleop-teleoperated":
      return adjusting(original, "delayTime", "teleopTime", [0, 30], [15, 600], deltaSeconds);
    case "transitionShift-allianceShift1":
      return adjusting(original, "transitionShift", "allianceShift", [0, 60], [1, 120], deltaSeconds, 1 / 4);
    case "allianceShift4-endgame":
      return adjusting(original, "allianceShift", "endgame", [1, 120], [0, 120], deltaSeconds, 4);
    default:
      return original;
  }
}

/** DSModel.applyPracticeTimingPreset: the official timing of the selected season. */
export function applyPreset(c: TimingConfiguration, preset: PracticePreset | undefined): TimingConfiguration {
  if (!preset) return c;
  return {
    ...c, autoTime: preset.autoTime, teleopTime: preset.teleopTime, delayTime: preset.teleopDelay, startDelay: 0,
    transitionShift: 10, allianceShift: 25, endgame: 30,
  };
}

export async function presetForYear(year: number): Promise<PracticePreset | undefined> {
  try { return (await core.practicePresets()).find((p) => p.year === year); } catch { return undefined; }
}

/** The config handed to the sequencer when Start is pressed (same shape as DSModel.startPractice). */
export function sequencerConfig(c: TimingConfiguration, preset: PracticePreset | undefined): Parameters<typeof core.practiceStart>[0] {
  const rebuilt = usesRebuiltTeleop(c);
  return {
    autoTime: c.autoTime, teleopTime: teleopTotal(c), delayTime: c.delayTime, startDelay: c.startDelay,
    transitionShift: rebuilt ? c.transitionShift : undefined,
    allianceShift: rebuilt ? c.allianceShift : undefined,
    endgame: rebuilt ? c.endgame : undefined,
    warningTime: preset?.endgameWarningTime ?? undefined,
  };
}
