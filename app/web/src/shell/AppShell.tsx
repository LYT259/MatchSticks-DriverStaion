import { useState, type ReactNode } from "react";
import { t } from "../i18n";
import type { CoreStatus } from "../core";
import { derive, type Derived } from "../status";
import { useCoreStatus } from "../hooks";
import { pageTitle, Sidebar, type Page } from "./Sidebar";
import { StatusBar } from "./StatusBar";
import { SafetyBar } from "./SafetyBar";

export function AppShell({ render }: { render: (page: Page, status: CoreStatus, derived: Derived) => ReactNode }) {
  const [page, setPage] = useState<Page>("operation");
  const status = useCoreStatus();
  const derived = derive(status);
  const team = 0; // team number arrives with the Connection page (next slice)
  return (
    <div className="shell">
      <Sidebar current={page} onSelect={setPage} team={team} />
      <main className="main">
        <header className="page-head"><h1>{pageTitle(page)}</h1></header>
        <StatusBar status={status} derived={derived} onNavigate={setPage} />
        <div className="content">{render(page, status, derived)}</div>
        <hr className="hdivider" />
        <SafetyBar status={status} derived={derived} />
      </main>
    </div>
  );
}

export function PlaceholderPage() {
  return <div className="operation"><div className="panel"><p className="placeholder">{t("本页将在后续阶段迁入。")}</p></div></div>;
}
