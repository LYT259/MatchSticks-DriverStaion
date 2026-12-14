import { useState, type ReactNode } from "react";
import type { CoreStatus } from "../core";
import type { AIHostError, AISnapshot } from "../ai";
import { AIHostProvider, useAIHostController } from "../aiHost";
import { derive, type Derived } from "../status";
import { useCoreStatus } from "../hooks";
import { pageTitle, Sidebar, type Page } from "./Sidebar";
import { StatusBar } from "./StatusBar";
import { SafetyBar } from "./SafetyBar";

export function AppShell({ render, reference }: {
  render: (page: Page, status: CoreStatus, derived: Derived, onNavigate: (p: Page) => void) => ReactNode;
  reference?: {
    page: Page;
    setPage: (p: Page) => void;
    status: CoreStatus;
    team: number;
    systemDark: boolean;
    aiFixture?: { snapshot: AISnapshot | null; stale?: boolean; loadError?: AIHostError | null } | null;
  };
}) {
  const [statePage, setStatePage] = useState<Page>("operation");
  const page = reference?.page ?? statePage;
  const setPage = reference?.setPage ?? setStatePage;
  const liveStatus = useCoreStatus();
  const status = reference?.status ?? liveStatus;
  const derived = derive(status);
  const team = reference?.team ?? derived.team;
  const aiHost = useAIHostController({
    activePage: page === "ai",
    frozenFixture: reference ? (reference.aiFixture ?? { snapshot: null }) : null,
  });
  const showPersistentAIBadge = !reference || Boolean(reference.aiFixture) || page === "ai";
  return (
    <AIHostProvider value={aiHost}>
      <div className="shell">
        <Sidebar current={page} onSelect={setPage} team={team} systemDark={reference?.systemDark ?? false} room={status.room} ai={showPersistentAIBadge ? aiHost : undefined} />
        <main className="main">
          <header className="page-head"><h1 className={hasCJK(pageTitle(page)) ? "cjk-tight" : undefined}>{pageTitle(page)}</h1></header>
          <StatusBar status={status} derived={derived} onNavigate={setPage} ai={showPersistentAIBadge ? aiHost : undefined} />
          <div className="main-divider" />
          <div className="main-content">
            {render(page, status, derived, setPage)}
          </div>
          <div className="main-divider" />
          <SafetyBar status={status} derived={derived} onNavigate={setPage} currentPage={page} />
        </main>
      </div>
    </AIHostProvider>
  );
}

import { hasCJK } from "../i18n";
