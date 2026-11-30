import { useState, type ReactNode } from "react";
import { useConnection } from "../connection";
import { t } from "../i18n";
import type { CoreStatus } from "../core";
import { derive, type Derived } from "../status";
import { useCoreStatus } from "../hooks";
import { ConnectionPage } from "../pages/ConnectionPage";
import { pageTitle, Sidebar, type Page } from "./Sidebar";
import { StatusBar } from "./StatusBar";
import { SafetyBar } from "./SafetyBar";

export function AppShell({ render, reference }: {
  render: (page: Page, status: CoreStatus, derived: Derived) => ReactNode;
  reference?: { page: Page; setPage: (p: Page) => void; status: CoreStatus; team: number };
}) {
  const [statePage, setStatePage] = useState<Page>("operation");
  const page = reference?.page ?? statePage;
  const setPage = reference?.setPage ?? setStatePage;
  const liveStatus = useCoreStatus();
  const status = reference?.status ?? liveStatus;
  const derived = derive(status);
  const connection = useConnection();
  const team = reference?.team ?? (connection.applied?.team ?? 0);
  return (
    <div className="shell">
      <Sidebar current={page} onSelect={setPage} team={team} />
      <main className="main">
        <header className="page-head"><h1>{pageTitle(page)}</h1></header>
        <StatusBar status={status} derived={derived} onNavigate={setPage} />
        <div className="content">
          {page === "setup" ? (
            <ConnectionPage status={status} derived={derived} draft={connection.draft} onDraftChange={connection.setDraft}
              applied={connection.applied} running={connection.running} onApply={connection.apply} onRevert={connection.revert} />
          ) : render(page, status, derived)}
        </div>
        <hr className="hdivider" />
        <SafetyBar status={status} derived={derived} />
      </main>
    </div>
  );
}

export function PlaceholderPage() {
  return <div className="operation"><div className="panel"><p className="placeholder">{t("本页将在后续阶段迁入。")}</p></div></div>;
}
