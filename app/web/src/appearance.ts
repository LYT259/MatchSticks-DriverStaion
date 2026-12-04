// Appearance — the same three choices the SwiftUI app has (system / light / dark). The effective
// theme is set on <html data-theme> so tokens.css needs no media query duplication.
export type AppearanceMode = "system" | "light" | "dark";

let mode: AppearanceMode = "system";
const media = window.matchMedia("(prefers-color-scheme: dark)");

function apply() {
  const dark = mode === "dark" || (mode === "system" && media.matches);
  const root = document.documentElement;
  root.dataset.theme = dark ? "dark" : "light";
  root.style.colorScheme = dark ? "dark" : "light";
}

export function initAppearance(override?: AppearanceMode) {
  if (override) mode = override;
  apply();
  media.addEventListener("change", apply);
}

export function setAppearanceMode(next: AppearanceMode) {
  mode = next;
  apply();
}
