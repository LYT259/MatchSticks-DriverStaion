import type { CSSProperties } from "react";
import manifest from "../assets/symbols/symbols.json";

// SF Symbols exported by scripts/export-sf-symbols.swift, one bitmap per (name, point size, weight).
// Rendered as an alpha mask filled with currentColor — the same template rendering SwiftUI uses for
// Image(systemName:) tinted by foregroundStyle.
const files = import.meta.glob("../assets/symbols/*@2x.png", { eager: true, query: "?url", import: "default" }) as Record<string, string>;
const sizes = manifest as Record<string, { w: number; h: number }>;

export type SymbolWeight = "light" | "regular" | "medium" | "semibold" | "bold";

export function Symbol({ name, size, weight = "regular", style }: {
  name: string; size: number; weight?: SymbolWeight; style?: CSSProperties;
}) {
  const key = `${name}@${size}-${weight}`;
  const url = files[`../assets/symbols/${key}@2x.png`];
  const box = sizes[key];
  // Unknown names render nothing, like `Image(systemName:)` for a name the system does not have.
  if (!url || !box) {
    console.warn(`SF Symbol "${key}" is not available`);
    return null;
  }
  return (
    <span
      aria-hidden="true"
      className="sym"
      style={{ width: box.w, height: box.h, WebkitMaskImage: `url("${url}")`, maskImage: `url("${url}")`, ...style }}
    />
  );
}
