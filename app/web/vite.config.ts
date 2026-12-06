import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Tauri expects a fixed port in dev; `clearScreen: false` keeps Rust panics visible in the terminal.
export default defineConfig({
  plugins: [react()],
  root: __dirname,
  clearScreen: false,
  server: { port: 5173, strictPort: true },
  envPrefix: ["VITE_", "TAURI_ENV_*"],
  build: { outDir: "dist", target: ["es2022", "chrome105", "safari15"] },
});
