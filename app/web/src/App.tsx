import { useState } from "react";
import { Shell, type Page } from "./shell/Shell";
import { OperationView } from "./pages/OperationView";
import { SetupView, type ConnectionSettings } from "./pages/SetupView";
import { DSPanel } from "./components/ui";
import { t, useLanguage } from "./i18n";

const PAGE_TITLES: Record<Page, string> = {
  operation: "驾驶", setup: "连接", usb: "手柄", mac: "Mac", robot: "机器人", camera: "摄像头", messages: "控制台", permissions: "权限与帮助", settings: "设置",
};

export default function App() {
  useLanguage();
  const [page, setPage] = useState<Page>("operation");
  const [settings, setSettings] = useState<ConnectionSettings>({ team: 0, manualIp: "", protocolKind: 0 });
  return (
    <Shell page={page} onNavigate={setPage} team={settings.team}>
      {page === "operation" && <OperationView />}
      {page === "setup" && <SetupView settings={settings} onApplied={setSettings} />}
      {page !== "operation" && page !== "setup" && <PlaceholderPage title={t(PAGE_TITLES[page])} />}
    </Shell>
  );
}

/** Pages not ported yet: a DSPanel with a DSEmptyState-like block, so the shell stays navigable. */
function PlaceholderPage({ title }: { title: string }) {
  return (
    <div className="page-inner">
      <DSPanel title="">
        <div className="placeholder-page">
          <div className="title">{title}</div>
          <div className="detail">{t("此页按现有 SwiftUI 界面逐页移植中，尚未接入。当前原型已可从「连接」页配置并连接机器人。")}</div>
        </div>
      </DSPanel>
    </div>
  );
}
