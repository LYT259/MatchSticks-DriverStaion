import React from "react";
import ReactDOM from "react-dom/client";
import App from "./App";
import { initAppearance, setAppearanceMode } from "./appearance";
import { invoke } from "@tauri-apps/api/core";
import "./styles/base.css";
import "./styles/shell.css";

initAppearance();
invoke<string | null>("appearance_override")
  .then((mode) => { if (mode === "light" || mode === "dark") setAppearanceMode(mode); })
  .catch(() => {});

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>,
);
