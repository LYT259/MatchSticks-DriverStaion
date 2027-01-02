import React from "react";
import ReactDOM from "react-dom/client";
// Global styles first so page styles (imported through App) can override them.
import "./styles/tokens.css";
import "./styles/ui.css";
import App from "./App";
import { applyDocumentLanguage } from "./i18n";
import { initSavedPreferences } from "./preferences";

initSavedPreferences();
applyDocumentLanguage();
ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>,
);
