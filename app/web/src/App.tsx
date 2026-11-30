import { useState } from "react";
import { AppShell, PlaceholderPage } from "./shell/AppShell";
import type { Page } from "./shell/Sidebar";
import { OperationPage } from "./pages/OperationPage";
import type { CoreStatus } from "./core";
import type { Derived } from "./status";
import { applyDocumentLanguage, forceLanguage } from "./i18n";
import { isReferenceMode, referenceLanguage, referenceStatus, REFERENCE_TEAM, referenceSystemDark, type ReferenceState } from "./reference";

function renderPage(page: Page, status: CoreStatus, derived: Derived) {
  return page === "operation" ? <OperationPage status={status} derived={derived} /> : <PlaceholderPage />;
}

function LiveApp() {
  return <AppShell render={renderPage} />;
}

/** Pixel-parity capture mode (`?reference=1`): the Rust shell drives page/state via window.__msdsReference. */
function ReferenceApp() {
  forceLanguage(referenceLanguage());
  applyDocumentLanguage();
  const [page, setPage] = useState<Page>("operation");
  const [state, setState] = useState<ReferenceState>("disconnected");
  (window as unknown as { __msdsReference?: unknown }).__msdsReference = {
    render(nextPage: Page, nextState: ReferenceState) { setPage(nextPage); setState(nextState); },
  };
  return <AppShell render={renderPage} reference={{ page, setPage, status: referenceStatus(state), team: REFERENCE_TEAM[state], systemDark: referenceSystemDark() }} />;
}

export default function App() {
  return isReferenceMode() ? <ReferenceApp /> : <LiveApp />;
}
