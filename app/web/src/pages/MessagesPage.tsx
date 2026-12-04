import { useState } from "react";
import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { EmptyState } from "../components/EmptyState";
import type { PageProps } from "./types";
import "./Messages.css";

registerTranslations({
  "消息来源": "Message Source", "机器人输出": "Robot Output", "错误与警告": "Errors & Warnings", "应用事件": "App Events",
  "搜索当前消息": "Search current messages", "正在跟随": "Following", "继续跟随": "Resume Following",
  "暂停自动滚动；仍继续接收消息": "Pause auto-scrolling; new messages keep arriving", "滚动到最新消息": "Scroll to the latest message",
  "清空": "Clear", "已暂停自动滚动，仍在接收消息": "Auto-scroll paused; messages keep arriving", "机器人未连接": "No robot connected",
  "%d 条消息": "%d messages", "找到 %d 条 · 共 %d 条": "%d matches · %d total", "清除搜索": "Clear Search",
  "暂无消息": "No messages yet", "暂无错误或警告": "No errors or warnings", "没有匹配的消息": "No matching messages",
  "机器人程序的输出会显示在这里。": "Robot program output appears here.", "新消息会自动显示在这里。": "New messages appear here automatically.",
  "尝试更短的关键词，或清除搜索。": "Try a shorter keyword, or clear the search.", "错误": "Error", "警告": "Warning",
  "代码 %d": "Code %d", "调用详情": "Call Details", "搜索手柄": "Search Joysticks", "没有匹配的手柄": "No matching joysticks",
});

type Source = "console" | "errors" | "events";

function LogLines({ lines }: { lines: string[] }) {
  return (
    <div className="messages-log">
      {lines.length === 0 ? null : (
        <div className="log-lines">
          {lines.map((text, index) => <div key={index} className="log-line mono">{text}</div>)}
        </div>
      )}
    </div>
  );
}

/** Console page — port of MessagesView (tabs, search, follow/clear, footer). */
export function MessagesPage({ status }: PageProps) {
  const [source, setSource] = useState<Source>("console");
  const [query, setQuery] = useState("");
  const [follows, setFollows] = useState(true);
  const [cleared, setCleared] = useState(false);
  const lines = cleared ? [] : status.logs;
  const filtered = lines.filter((text) => query === "" || text.toLowerCase().includes(query.toLowerCase()));
  const summary = query === "" ? t("%d 条消息").replace("%d", String(lines.length))
    : t("找到 %d 条 · 共 %d 条").replace("%d", String(filtered.length)).replace("%d", String(lines.length));
  const empty = filtered.length === 0;

  return (
    <div className="messages">
      <div className="messages-top">
        <div className="messages-tabs">
          {(["console", "errors", "events"] as const).map((id) => (
            <button key={id} type="button" aria-pressed={source === id} onClick={() => setSource(id)}>
              {t(id === "console" ? "机器人输出" : id === "errors" ? "错误与警告" : "应用事件")}
            </button>
          ))}
        </div>
        <div className="messages-tools">
          <div className="search-field">
            <Symbol name="magnifyingglass" size={12} />
            <input value={query} placeholder={t("搜索当前消息")} aria-label={t("搜索当前消息")} onChange={(e) => setQuery(e.target.value)} />
            {query ? (
              <button type="button" className="clear-search" title={t("清除搜索")} aria-label={t("清除搜索")} onClick={() => setQuery("")}><Symbol name="xmark.circle.fill" size={12} /></button>
            ) : null}
          </div>
          <span className="grow" />
          {source !== "errors" ? (
            <>
              <button type="button" className={`btn${follows ? " accent-text" : ""}`} title={follows ? t("暂停自动滚动；仍继续接收消息") : t("滚动到最新消息")} onClick={() => setFollows(!follows)}>
                <Symbol name={follows ? "pause" : "arrow.down.to.line"} size={12} weight="medium" />{follows ? t("正在跟随") : t("继续跟随")}
              </button>
              <button type="button" className="btn" disabled={lines.length === 0} onClick={() => setCleared(true)}><Symbol name="trash" size={12} weight="medium" />{t("清空")}</button>
            </>
          ) : null}
        </div>
      </div>
      <div className="main-divider" />
      <div className="messages-body">
        {empty ? (
          <EmptyState
            symbol={query ? "magnifyingglass" : source === "errors" ? "checkmark.circle" : "text.alignleft"}
            title={query ? t("没有匹配的消息") : source === "errors" ? t("暂无错误或警告") : t("暂无消息")}
            detail={query ? t("尝试更短的关键词，或清除搜索。") : source === "console" ? t("机器人程序的输出会显示在这里。") : t("新消息会自动显示在这里。")}
            minHeight={230} />
        ) : <LogLines lines={filtered} />}
      </div>
      <div className="main-divider" />
      <div className="messages-footer caption secondary">
        <span>{summary}</span>
        <span className="grow" />
        {source !== "errors" && !follows ? <span>{t("已暂停自动滚动，仍在接收消息")}</span>
          : status.commState !== "connected" ? <span>{t("机器人未连接")}</span> : null}
      </div>
    </div>
  );
}
