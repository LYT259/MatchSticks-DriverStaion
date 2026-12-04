// SF Symbols on macOS come from the system at runtime: the `symbol_image` command renders the glyph
// the SwiftUI screens draw (same point size and weight). Elsewhere, or if that fails, the drawn
// stand-ins in ui.tsx are shown.
import { useEffect, useSyncExternalStore } from "react";
import { invoke } from "@tauri-apps/api/core";

export type SymbolWeight = "regular" | "medium" | "semibold" | "bold";
export interface SymbolImage { src: string; w: number; h: number }

const images = new Map<string, SymbolImage | null>();
const requested = new Set<string>();
const subscribers = new Set<() => void>();

function subscribe(notify: () => void) {
  subscribers.add(notify);
  return () => { subscribers.delete(notify); };
}

function request(key: string, name: string, size: number, weight: SymbolWeight, scale: number) {
  requested.add(key);
  invoke<SymbolImage | null>("symbol_image", { name, size, weight, scale })
    .catch(() => null)
    .then((image) => { images.set(key, image); subscribers.forEach((notify) => notify()); });
}

/** `undefined` while the glyph is still being rendered; `null` when there is none. */
export function useSymbolImage(name: string, size: number, weight: SymbolWeight): SymbolImage | null | undefined {
  const scale = Math.max(1, Math.round(window.devicePixelRatio || 1));
  const key = `${name}@${size}-${weight}@${scale}`;
  useEffect(() => {
    if (!images.has(key) && !requested.has(key)) request(key, name, size, weight, scale);
  }, [key, name, size, weight, scale]);
  return useSyncExternalStore(subscribe, () => images.get(key));
}
