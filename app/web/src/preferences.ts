// Shared persisted UI preferences with reactive subscriptions (language, appearance, icon style).
import { useEffect, useState } from "react";
import { applyDocumentLanguage, forceLanguage } from "./i18n";
import { isReferenceMode } from "./reference";

export type Appearance = "system" | "light" | "dark";
export type IconStyle = "color" | "monochrome";

export const PREF_KEY = "matchsticks.driverStaion.preferences";

export interface Prefs {
  language: "system" | "english" | "chinese";
  appearance: Appearance;
  miniReference: string;
  seasonYear: number;
  iconStyle: IconStyle;
  iconAppearance: Appearance;
  sounds: boolean;
  enableSounds: boolean;
  updateChannel: "stable" | "beta";
  competition: string;
  matchType: number;
  gameData: string;
  dslog: boolean;
  recording: boolean;
  diagnostics: boolean;
}

export const DEFAULT_PREFS: Prefs = {
  language: "system",
  appearance: "system",
  miniReference: "FRC Driver Station",
  seasonYear: 2026,
  iconStyle: "color",
  iconAppearance: "system",
  sounds: true,
  enableSounds: true,
  updateChannel: "beta",
  competition: "",
  matchType: 0,
  gameData: "",
  dslog: false,
  recording: false,
  diagnostics: false,
};

function readStoragePrefs(): Prefs {
  try {
    if (typeof localStorage === "undefined") return { ...DEFAULT_PREFS };
    const raw = localStorage.getItem(PREF_KEY);
    return raw ? { ...DEFAULT_PREFS, ...(JSON.parse(raw) as Partial<Prefs>) } : { ...DEFAULT_PREFS };
  } catch {
    return { ...DEFAULT_PREFS };
  }
}

let currentPrefs: Prefs | null = null;
const listeners = new Set<() => void>();

export function getPreferences(): Prefs {
  if (currentPrefs === null) {
    currentPrefs = readStoragePrefs();
  }
  return currentPrefs;
}

function notify(): void {
  for (const listener of listeners) listener();
}

export function applyLanguagePreference(language: Prefs["language"]): void {
  if (isReferenceMode()) return;
  forceLanguage(language === "english" ? "en" : language === "chinese" ? "zh" : null);
  applyDocumentLanguage();
}

export function applyAppearancePreference(mode: Appearance): void {
  if (isReferenceMode()) return;
  if (typeof document !== "undefined") {
    if (mode === "system") {
      delete document.documentElement.dataset.theme;
    } else {
      document.documentElement.dataset.theme = mode;
    }
  }
  if (typeof window !== "undefined" && "__TAURI_INTERNALS__" in window) {
    try {
      void import("@tauri-apps/api/window")
        .then(({ getCurrentWindow }) => getCurrentWindow().setTheme(mode === "system" ? null : mode))
        .catch(() => undefined);
    } catch {
      /* not running inside Tauri */
    }
  }
}

/** Restores persisted language & appearance on app startup (skipped in ?reference=1 captures). */
export function initSavedPreferences(): Prefs {
  const prefs = readStoragePrefs();
  currentPrefs = prefs;
  if (!isReferenceMode()) {
    applyLanguagePreference(prefs.language);
    applyAppearancePreference(prefs.appearance);
  }
  return prefs;
}

export function updatePreference<K extends keyof Prefs>(key: K, value: Prefs[K]): Prefs {
  const next = { ...getPreferences(), [key]: value };
  currentPrefs = next;
  try {
    if (typeof localStorage !== "undefined") {
      localStorage.setItem(PREF_KEY, JSON.stringify(next));
    }
  } catch {
    /* storage unavailable */
  }
  if (key === "language") applyLanguagePreference(next.language);
  if (key === "appearance") applyAppearancePreference(next.appearance);
  notify();
  return next;
}

export function usePreferences(): [Prefs, <K extends keyof Prefs>(key: K, value: Prefs[K]) => void] {
  const [prefs, setPrefs] = useState<Prefs>(() => getPreferences());
  useEffect(() => {
    const sync = () => setPrefs(getPreferences());
    listeners.add(sync);
    sync();
    return () => {
      listeners.delete(sync);
    };
  }, []);
  return [prefs, updatePreference];
}

export function useSystemDark(): boolean {
  const [dark, setDark] = useState<boolean>(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return false;
    return window.matchMedia("(prefers-color-scheme: dark)").matches;
  });
  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return;
    const mq = window.matchMedia("(prefers-color-scheme: dark)");
    const onChange = (event: MediaQueryListEvent) => setDark(event.matches);
    setDark(mq.matches);
    if (typeof mq.addEventListener === "function") {
      mq.addEventListener("change", onChange);
      return () => mq.removeEventListener("change", onChange);
    }
    return undefined;
  }, []);
  return dark;
}

export function resolveEffectiveDark(appearance: Appearance, systemDark: boolean): boolean {
  if (appearance === "dark") return true;
  if (appearance === "light") return false;
  return systemDark;
}

/** Test-only helper to reset cached preferences between isolated test runs. */
export function resetPreferencesForTests(): void {
  currentPrefs = null;
  listeners.clear();
}
