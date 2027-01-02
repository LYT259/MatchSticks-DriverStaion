import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { EmptyState } from "../components/EmptyState";
import type { PageProps } from "./types";
import "./Camera.css";

registerTranslations({
  "摄像头": "Camera", "模拟器 MOCK 图像源（真实 SystemCore 流协议待实测）": "Simulator MOCK image source (real SystemCore stream protocol unverified)",
  "摄像头画面（模拟器图像源）": "Camera picture (simulator image source)", "刷新": "Refresh", "未刷新": "Not refreshed",
  "点「刷新」从 MOCK 通道取一帧": "Press Refresh to fetch one frame from the MOCK channel",
  "真实 SystemCore 摄像头流协议尚未核查（无实机）——本通道仅为模拟器自定义 MOCK，接入真机时按抓包事实替换（协议档案「待实测」清单）。":
    "The real SystemCore camera stream is unverified (no hardware) — this channel is only the simulator's custom MOCK; replace it with the captured facts when a real robot is attached (\"unverified\" list in the protocol dossier).",
  "获取中…": "Fetching…", "限流中（%.0fs 后可再刷）": "Rate limited (retry in %.0f s)", "地址无效": "Invalid address",
  "失败：%@": "Failed: %@", "失败：非 JPEG 响应": "Failed: not a JPEG response", "已更新（%d KB）": "Updated (%d KB)",
});

const MOCK_HOST = "127.0.0.1:6769";
const JPEG_DATA_URI_PREFIX = "data:image/jpeg;base64,";

function hasTauriInternals(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

function estimateBase64Bytes(b64: string): number {
  const cleaned = b64.trim();
  const padding = cleaned.endsWith("==") ? 2 : cleaned.endsWith("=") ? 1 : 0;
  return Math.max(0, Math.floor((cleaned.length * 3) / 4) - padding);
}

/** Camera page — port of CameraView + CameraMockPanel (one frame on demand from the simulator's MOCK channel). */
export function CameraPage(_props: PageProps) {
  const [statusKind, setStatusKind] = useState<
    | { kind: "idle" }
    | { kind: "fetching" }
    | { kind: "rateLimited"; seconds: number }
    | { kind: "nonJpeg" }
    | { kind: "updated"; kb: number }
    | { kind: "error"; detail: string }
  >({ kind: "idle" });
  const [image, setImage] = useState<string | null>(null);
  const lastFetched = useRef<number | null>(null);
  const activeObjectUrl = useRef<string | null>(null);

  const revokeObjectUrl = () => {
    if (activeObjectUrl.current) {
      URL.revokeObjectURL(activeObjectUrl.current);
      activeObjectUrl.current = null;
    }
  };

  useEffect(() => () => revokeObjectUrl(), []);

  const statusText = (() => {
    switch (statusKind.kind) {
      case "idle": return t("未刷新");
      case "fetching": return t("获取中…");
      case "rateLimited": return t("限流中（%.0fs 后可再刷）").replace("%.0f", String(statusKind.seconds));
      case "nonJpeg": return t("失败：非 JPEG 响应");
      case "updated": return t("已更新（%d KB）").replace("%d", String(statusKind.kb));
      case "error": return t("失败：%@").replace("%@", statusKind.detail);
    }
  })();

  const refresh = async () => {
    const now = Date.now();
    if (lastFetched.current !== null && now - lastFetched.current < 1000) {
      setStatusKind({ kind: "rateLimited", seconds: Math.ceil((1000 - (now - lastFetched.current)) / 1000) });
      return;
    }
    lastFetched.current = now;
    setStatusKind({ kind: "fetching" });
    try {
      if (hasTauriInternals()) {
        // Route via Tauri Rust IPC so strict production CSP (connect-src 'self' ipc: http://ipc.localhost) is never violated.
        const dataUri = await invoke<string>("camera_fetch_mock_frame");
        if (typeof dataUri !== "string" || !dataUri.startsWith(JPEG_DATA_URI_PREFIX)) {
          setStatusKind({ kind: "nonJpeg" });
          return;
        }
        const bytes = estimateBase64Bytes(dataUri.slice(JPEG_DATA_URI_PREFIX.length));
        if (bytes <= 4) {
          setStatusKind({ kind: "nonJpeg" });
          return;
        }
        revokeObjectUrl();
        setImage(dataUri);
        setStatusKind({ kind: "updated", kb: Math.max(1, Math.floor(bytes / 1024)) });
        return;
      }
      const response = await fetch(`http://${MOCK_HOST}/frame.jpg`, { cache: "no-store", signal: AbortSignal.timeout(4000) });
      if (response.status !== 200) { setStatusKind({ kind: "nonJpeg" }); return; }
      const blob = await response.blob();
      if (blob.size <= 4 || blob.type !== "image/jpeg") { setStatusKind({ kind: "nonJpeg" }); return; }
      const nextUrl = URL.createObjectURL(blob);
      revokeObjectUrl();
      activeObjectUrl.current = nextUrl;
      setImage(nextUrl);
      setStatusKind({ kind: "updated", kb: Math.max(1, Math.floor(blob.size / 1024)) });
    } catch (error) {
      setStatusKind({ kind: "error", detail: error instanceof Error ? error.message : String(error) });
    }
  };

  return (
    <div className="scroll-page camera">
      <Panel title={t("摄像头")} subtitle={t("模拟器 MOCK 图像源（真实 SystemCore 流协议待实测）")}>
        <div className="camera-body">
          <div className="camera-head">
            <span className="badge tone-warning"><Symbol name="video" size={11} weight="medium" />MOCK</span>
            <span className="fs12 w-medium">{t("摄像头画面（模拟器图像源）")}</span>
            <span className="grow" />
            <span className="caption secondary tabular" data-testid="camera-status">{statusText}</span>
            <button type="button" className="btn" data-testid="camera-refresh" onClick={refresh}><Symbol name="arrow.clockwise" size={12} weight="medium" />{t("刷新")}</button>
          </div>
          <div className="camera-frame">
            {image ? <img className="camera-image" src={image} alt="" data-testid="camera-image" /> : <EmptyState symbol="video.slash" title={t("点「刷新」从 MOCK 通道取一帧")} minHeight={170} />}
          </div>
          <span className="caption secondary">{t("真实 SystemCore 摄像头流协议尚未核查（无实机）——本通道仅为模拟器自定义 MOCK，接入真机时按抓包事实替换（协议档案「待实测」清单）。")}</span>
        </div>
      </Panel>
    </div>
  );
}
