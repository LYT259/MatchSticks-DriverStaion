import { useState } from "react";
import { AppShell } from "./shell/AppShell";
import type { Page } from "./shell/Sidebar";
import { OperationPage } from "./pages/OperationPage";
import { PracticeRoomPage } from "./pages/PracticeRoomPage";
import { SetupPage } from "./pages/SetupPage";
import { JoysticksPage } from "./pages/JoysticksPage";
import { MacPage } from "./pages/MacPage";
import { RobotPage } from "./pages/RobotPage";
import { CameraPage } from "./pages/CameraPage";
import { MessagesPage } from "./pages/MessagesPage";
import { PermissionsPage } from "./pages/PermissionsPage";
import { SettingsPage } from "./pages/SettingsPage";
import type { CoreStatus } from "./core";
import type { Derived } from "./status";
import type { PageProps } from "./pages/types";
import { applyDocumentLanguage, forceLanguage } from "./i18n";
import { isReferenceMode, referenceLanguage, referenceRoomState, referenceRoomStatus, referenceStatus, REFERENCE_TEAM, referenceSystemDark, type ReferenceState } from "./reference";

const PAGES: Record<Page, (props: PageProps) => React.JSX.Element> = {
  operation: OperationPage, room: PracticeRoomPage, setup: SetupPage, joysticks: JoysticksPage, mac: MacPage, robot: RobotPage,
  camera: CameraPage, messages: MessagesPage, permissions: PermissionsPage, settings: SettingsPage,
};

function renderPage(page: Page, status: CoreStatus, derived: Derived, onNavigate: (next: Page) => void) {
  const Page = PAGES[page];
  return <Page status={status} derived={derived} onNavigate={onNavigate} />;
}

function LiveApp() {
  return <AppShell render={renderPage} />;
}

/** Pixel-parity capture mode (`?reference=1`): the reference tools drive page/state via window.__msdsReference. */
function ReferenceApp() {
  forceLanguage(referenceLanguage());
  applyDocumentLanguage();
  const [page, setPage] = useState<Page>("operation");
  const [state, setState] = useState<ReferenceState>("disconnected");
  (window as unknown as { __msdsReference?: unknown }).__msdsReference = {
    render(nextPage: Page, nextState: ReferenceState) { setPage(nextPage); setState(nextState); },
  };
  const status = referenceRoomStatus(referenceRoomState(), referenceStatus(state));
  return <AppShell render={renderPage} reference={{ page, setPage, status, team: REFERENCE_TEAM[state], systemDark: referenceSystemDark() }} />;
}

export default function App() {
  return isReferenceMode() ? <ReferenceApp /> : <LiveApp />;
}
