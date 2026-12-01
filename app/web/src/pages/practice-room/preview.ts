// UI-only fixtures and transitions matching PracticeRoomState.swift on experimental/multiplayer.
export const phases = ["auto", "transition", "teleop"] as const;
export type Phase = typeof phases[number];
export const stations = ["R1", "R2", "R3", "B1", "B2", "B3"] as const;
export type Station = typeof stations[number];

export interface Member {
  id: string;
  station: Station;
  ready: boolean;
  permissions: Phase[];
}

export interface Room {
  stage: "lobby" | "running" | "finished";
  code: string;
  localId: string;
  members: Member[];
  durations: Record<Phase, number>;
  phase: Phase;
  lineup: Member[];
}

export type Preview = { stage: "entry"; code: string } | Room;

export type Action =
  | { type: "code"; value: string }
  | { type: "create" | "join" | "leave" | "ready" | "start" | "simulateStart" | "advance" | "finish" | "lobby" }
  | { type: "assign"; id: string; station: Station }
  | { type: "duration"; phase: Phase; seconds: number }
  | { type: "permission"; id: string; phase: Phase; allowed: boolean };

export const initialPreview: Preview = { stage: "entry", code: "" };
export const hostId = "DS H";

function demoRoom(code: string, localId: string): Room {
  return {
    stage: "lobby", code, localId, phase: "auto", lineup: [],
    durations: { auto: 15, transition: 3, teleop: 135 },
    members: [
      { id: hostId, station: "R1", ready: false, permissions: [] },
      { id: "DS A", station: "B1", ready: true, permissions: ["auto"] },
      { id: "DS B", station: "R2", ready: false, permissions: ["transition"] },
      { id: "DS C", station: "B2", ready: true, permissions: [] },
    ],
  };
}

export function localMember(room: Room): Member {
  return room.members.find(member => member.id === room.localId)!;
}

export function canEdit(room: Room, phase: Phase): boolean {
  return room.stage === "lobby" && (room.localId === hostId || localMember(room).permissions.includes(phase));
}

export function previewReducer(state: Preview, action: Action): Preview {
  if (action.type === "leave") return initialPreview;
  if (state.stage === "entry") {
    if (action.type === "code") return { ...state, code: action.value.replace(/[^0-9]/g, "").slice(0, 6) };
    if (action.type === "create") return demoRoom("026451", hostId);
    if (action.type === "join" && state.code.length === 6) return demoRoom(state.code, "DS B");
    return state;
  }

  if (state.stage === "running") {
    if (action.type === "finish") return { ...state, stage: "finished" };
    if (action.type !== "advance") return state;
    const next = phases[phases.indexOf(state.phase) + 1];
    return next ? { ...state, phase: next } : { ...state, stage: "finished" };
  }

  if (state.stage === "finished") {
    if (action.type !== "lobby") return state;
    return {
      ...state, stage: "lobby", phase: "auto", lineup: [],
      members: state.members.map(member => ({ ...member, ready: false })),
    };
  }

  const host = state.localId === hostId;
  switch (action.type) {
    case "ready":
      return { ...state, members: state.members.map(member =>
        member.id === state.localId ? { ...member, ready: !member.ready } : member) };
    case "assign":
      if (!host || state.members.some(member => member.station === action.station && member.id !== action.id)) return state;
      return { ...state, members: state.members.map(member =>
        member.id === action.id ? { ...member, station: action.station } : member) };
    case "permission":
      if (!host || action.id === hostId) return state;
      return { ...state, members: state.members.map(member => {
        if (member.id !== action.id || member.permissions.includes(action.phase) === action.allowed) return member;
        const permissions = action.allowed
          ? [...member.permissions, action.phase]
          : member.permissions.filter(phase => phase !== action.phase);
        return { ...member, permissions };
      }) };
    case "duration":
      if (!canEdit(state, action.phase) || !Number.isInteger(action.seconds) || action.seconds < 1 || action.seconds > 999) return state;
      return { ...state, durations: { ...state.durations, [action.phase]: action.seconds } };
    case "start":
    case "simulateStart": {
      if (!localMember(state).ready || host !== (action.type === "start")) return state;
      const members = host ? state.members : state.members.map(member =>
        member.id === hostId ? { ...member, ready: true } : member);
      return { ...state, members, stage: "running", phase: "auto", lineup: members.filter(member => member.ready) };
    }
    default:
      return state;
  }
}
