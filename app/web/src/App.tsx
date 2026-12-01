import { useReducer, useState } from "react";
import { Shell, type Page } from "./shell/Shell";
import { OperationView, PlaceholderPage } from "./pages/OperationView";
import { SetupView, type ConnectionSettings } from "./pages/SetupView";
import { PracticeRoom } from "./pages/practice-room/PracticeRoom";
import { initialPreview, previewReducer } from "./pages/practice-room/preview";

export default function App() {
  const [page, setPage] = useState<Page>("operation");
  const [room, send] = useReducer(previewReducer, initialPreview);
  const [settings, setSettings] = useState<ConnectionSettings>({ team: 0, manualIp: "", protocolKind: 0 });
  return (
    <Shell page={page} onNavigate={setPage} team={settings.team}>
      {page === "operation" && <OperationView />}
      {page === "room" && <PracticeRoom room={room} send={send} />}
      {page === "setup" && <SetupView settings={settings} onApplied={setSettings} />}
      {page !== "operation" && page !== "room" && page !== "setup" && <PlaceholderPage title={{ usb: "手柄", mac: "Mac", robot: "机器人", camera: "摄像头", messages: "控制台", permissions: "权限与帮助", settings: "设置" }[page]} />}
    </Shell>
  );
}
