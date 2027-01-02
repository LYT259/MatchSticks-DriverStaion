import { t, registerTranslations } from "../i18n";
import { core } from "../core";
import { Symbol } from "../symbols/Symbol";
import { Panel } from "../components/Panel";
import { EmptyState } from "../components/EmptyState";
import type { PageProps } from "./types";
import "./Joysticks.css";

registerTranslations({
  "%d 个手柄": "%d joysticks", "重新扫描": "Rescan",
  "重新扫描已连接的手柄。": "Rescan connected joysticks.",
  "空闲": "Free", "已连接": "Connected", "拖到空闲卡即占据该槽位": "Drop onto a free card to take that slot",
  "轻点查看详情；拖动卡面调整顺序": "Click for details; drag the card to reorder",
  "槽位 %d": "Slot %d", "槽位 %d，%@": "Slot %d, %@", "上移一个槽位": "Move up one slot", "下移一个槽位": "Move down one slot",
  "只有槽位 0–5 会发送到机器人。将要使用的手柄移到这些槽位。": "Only slots 0–5 are sent to the robot. Move the joysticks you want to use into these slots.",
  "连接你的手柄": "Connect your joystick",
  "通过 USB 连接 HID 手柄或游戏控制器，设备会自动出现。\n如果没有出现，请检查连接线，然后重新扫描。":
    "Connect a HID joystick or game controller over USB and it appears automatically.\nIf it does not show up, check the cable and rescan.",
});

const SLOTS = [0, 1, 2, 3, 4, 5];

/** Joysticks page — port of USBDevicesView. The wire protocol always carries 6 slots, while
 *  `status.joystickCount` reports the real number of connected joysticks (0..6). */
export function JoysticksPage({ status }: PageProps) {
  const count = status.joystickCount;
  return (
    <div className="scroll-page joysticks">
      <div className="joy-header">
        <span className="headline">{t("%d 个手柄").replace("%d", String(count))}</span>
        <span className="grow" />
        <button type="button" className="btn" title={t("重新扫描已连接的手柄。")}
          onClick={() => { core.refresh().catch(() => undefined); }}>
          <Symbol name="arrow.clockwise" size={12} weight="medium" />{t("重新扫描")}
        </button>
      </div>
      <div className="joy-grid">
        {SLOTS.map((index) => {
          const occupied = index < count;
          const slotState = occupied ? t("已连接") : t("空闲");
          return (
            <div key={index} className="slot-card" title={t("槽位 %d，%@").replace("%d", String(index)).replace("%@", slotState)}>
              <span className="slot-number">{t("槽位 %d").replace("%d", String(index))}</span>
              <span className={occupied ? "slot-title" : "slot-title secondary"}>{slotState}</span>
            </div>
          );
        })}
      </div>
      {count === 0 ? (
        <Panel>
          <EmptyState symbol="gamecontroller" title={t("连接你的手柄")}
            detail={t("通过 USB 连接 HID 手柄或游戏控制器，设备会自动出现。\n如果没有出现，请检查连接线，然后重新扫描。")} />
        </Panel>
      ) : (
        <div className="callout secondary with-symbol"><Symbol name="info.circle" size={12} />{t("只有槽位 0–5 会发送到机器人。将要使用的手柄移到这些槽位。")}</div>
      )}
    </div>
  );
}
