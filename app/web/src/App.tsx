import { AppShell, PlaceholderPage } from "./shell/AppShell";
import type { Page } from "./shell/Sidebar";
import { OperationPage } from "./pages/OperationPage";
import type { CoreStatus } from "./core";
import type { Derived } from "./status";

export default function App() {
  return (
    <AppShell
      render={(page: Page, status: CoreStatus, derived: Derived) =>
        page === "operation" ? <OperationPage status={status} derived={derived} /> : <PlaceholderPage />}
    />
  );
}
