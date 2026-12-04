import { useRef, useState } from "react";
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

/** Camera page — port of CameraView + CameraMockPanel (one frame on demand from the simulator's MOCK channel). */
export function CameraPage(_props: PageProps) {
  const [status, setStatus] = useState(t("未刷新"));
  const [image, setImage] = useState<string | null>(null);
  const lastFetched = useRef<number | null>(null);

  const refresh = async () => {
    const now = Date.now();
    if (lastFetched.current !== null && now - lastFetched.current < 1000) {
      setStatus(t("限流中（%.0fs 后可再刷）").replace("%.0f", String(Math.ceil((1000 - (now - lastFetched.current)) / 1000))));
      return;
    }
    lastFetched.current = now;
    setStatus(t("获取中…"));
    try {
      const response = await fetch(`http://${MOCK_HOST}/frame.jpg`, { cache: "no-store", signal: AbortSignal.timeout(4000) });
      if (response.status !== 200) { setStatus(t("失败：非 JPEG 响应")); return; }
      const blob = await response.blob();
      if (blob.size <= 4 || blob.type !== "image/jpeg") { setStatus(t("失败：非 JPEG 响应")); return; }
      setImage(URL.createObjectURL(blob));
      setStatus(t("已更新（%d KB）").replace("%d", String(Math.floor(blob.size / 1024))));
    } catch (error) {
      setStatus(t("失败：%@").replace("%@", error instanceof Error ? error.message : String(error)));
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
          <span className="caption secondary tabular">{status}</span>
          <button type="button" className="btn" onClick={refresh}><Symbol name="arrow.clockwise" size={12} weight="medium" />{t("刷新")}</button>
        </div>
        <div className="camera-frame">
          {image ? <img className="camera-image" src={image} alt="" /> : <EmptyState symbol="video.slash" title={t("点「刷新」从 MOCK 通道取一帧")} minHeight={170} />}
        </div>
        <span className="caption secondary">{t("真实 SystemCore 摄像头流协议尚未核查（无实机）——本通道仅为模拟器自定义 MOCK，接入真机时按抓包事实替换（协议档案「待实测」清单）。")}</span>
        </div>
      </Panel>
    </div>
  );
}
