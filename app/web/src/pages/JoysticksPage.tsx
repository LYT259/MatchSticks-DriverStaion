import { t, registerTranslations } from "../i18n";
import { core } from "../core";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import type { PageProps } from "./types";
import "./Joysticks.css";

registerTranslations({
  "%d 个手柄": "%d joysticks", "重新扫描": "Rescan",
  "重新扫描已连接的手柄。应用在前台且未编辑文本时，也可按 F1。": "Rescan connected joysticks. With the app in front and no text being edited, F1 works too.",
  "空闲": "Free", "拖到空闲卡即占据该槽位": "Drop onto a free card to take that slot",
  "轻点查看详情；拖动卡面调整顺序": "Click for details; drag the card to reorder",
  "槽位 %d": "Slot %d", "槽位 %d，%@": "Slot %d, %@", "上移一个槽位": "Move up one slot", "下移一个槽位": "Move down one slot",
  "只有槽位 0–5 会发送到机器人。将要使用的手柄移到这些槽位。": "Only slots 0–5 are sent to the robot. Move the joysticks you want to use into these slots.",
  "连接你的手柄": "Connect your joystick",
  "通过 USB 连接 HID 手柄或游戏控制器，设备会自动出现。\n如果没有出现，请检查连接线，然后重新扫描。":
    "Connect a HID joystick or game controller over USB and it appears automatically.\nIf it does not show up, check the cable and rescan.",
});

const SLOTS = [0, 1, 2, 3, 4, 5];

/** Joysticks page — port of USBDevicesView. The core reports only the joystick count, so occupied cards
 *  (device name, skin, axes, buttons) have no data to show yet; the layout below covers the empty state. */
export function JoysticksPage({ status }: PageProps) {
  const count = status.joystickCount;
  return (
    <div className="scroll-page joysticks">
      <div className="joy-header">
        <span className="headline">{t("%d 个手柄").replace("%d", String(count))}</span>
        <span className="grow" />
        <button type="button" className="btn" title={t("重新扫描已连接的手柄。应用在前台且未编辑文本时，也可按 F1。")}
          onClick={() => { core.refresh().catch(() => undefined); }}>
          <Symbol name="arrow.clockwise" size={12} weight="medium" />{t("重新扫描")}
        </button>
      </div>
      <div className="joy-grid">
        {SLOTS.map((index) => (
          <div key={index} className="slot-card" title={t("拖到空闲卡即占据该槽位")}>
            <span className="slot-number">{t("槽位 %d").replace("%d", String(index))}</span>
            <span className="slot-title secondary">{t("空闲")}</span>
          </div>
        ))}
      </div>
      {count === 0 ? (
        <Panel>
          <div className="empty-state">
            <span className="empty-icon"><Symbol name="gamecontroller" size={30} weight="light" /></span>
            <span className="empty-title">{t("连接你的手柄")}</span>
            <span className="empty-detail secondary">{t("通过 USB 连接 HID 手柄或游戏控制器，设备会自动出现。\n如果没有出现，请检查连接线，然后重新扫描。")}</span>
          </div>
        </Panel>
      ) : (
        <div className="callout secondary with-symbol"><Symbol name="info.circle" size={12} />{t("只有槽位 0–5 会发送到机器人。将要使用的手柄移到这些槽位。")}</div>
      )}
    </div>
  );
}
