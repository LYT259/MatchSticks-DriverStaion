import { useEffect, useMemo, useRef, useState } from "react";
import { t, registerTranslations } from "../i18n";
import { Symbol } from "../symbols/Symbol";
import { EmptyState } from "../components/EmptyState";
import { Segmented } from "../components/Segmented";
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

export interface ErrorItem {
  id: string;
  isError: boolean;
  text: string;
}

const ERROR_PATTERN = /\b(error|err|fatal|exception|panic|estop|e-stop|brownout|watchdog|fault|refus\w*|denied)\b|错误|急停|欠压|看门狗|故障|拒绝/i;
const WARNING_PATTERN = /\b(warn|warning|timeout|disconnect|lost|dropped|stale)\b|警告|超时|断联|失联|过期/i;

export function formatEventLine(event: { seq: number; kind: string; value: string }): string {
  return event.value ? `#${event.seq} [${event.kind}] ${event.value}` : `#${event.seq} [${event.kind}]`;
}

export function selectVisibleConsoleLines(
  logs: string[],
  logSeq: number,
  clearedLogSeq: number,
  clearedLogCount: number,
): string[] {
  const total = logs.length;
  if (clearedLogSeq === 0 && clearedLogCount === 0) return logs;
  if (logSeq > 0 && clearedLogSeq > 0) {
    const incoming = Math.max(0, logSeq - clearedLogSeq);
    if (incoming === 0) return [];
    return incoming >= total ? logs : logs.slice(total - incoming);
  }
  return clearedLogCount >= total ? [] : logs.slice(clearedLogCount);
}

export function selectErrorItems(
  consoleLines: string[],
  events: { seq: number; kind: string; value: string }[],
): ErrorItem[] {
  const items: ErrorItem[] = [];
  consoleLines.forEach((line, idx) => {
    if (ERROR_PATTERN.test(line)) {
      items.push({ id: `log-${idx}`, isError: true, text: line });
    } else if (WARNING_PATTERN.test(line)) {
      items.push({ id: `log-${idx}`, isError: false, text: line });
    }
  });
  events.forEach((ev) => {
    const text = formatEventLine(ev);
    if (isErrorEvent(ev.kind, ev.value)) {
      items.push({ id: `ev-${ev.seq}`, isError: true, text });
    } else if (isWarningEvent(ev.kind, ev.value)) {
      items.push({ id: `ev-${ev.seq}`, isError: false, text });
    }
  });
  return items;
}

function isErrorEvent(kind: string, value: string): boolean {
  return ERROR_PATTERN.test(`${kind} ${value}`);
}

function isWarningEvent(kind: string, value: string): boolean {
  return WARNING_PATTERN.test(`${kind} ${value}`);
}

function LogLines({ lines, follows }: { lines: string[]; follows: boolean }) {
  const scrollRef = useRef<HTMLDivElement>(null);
  const lastLine = lines.length > 0 ? lines[lines.length - 1] : "";

  useEffect(() => {
    if (!follows) return;
    const el = scrollRef.current;
    if (el) {
      el.scrollTop = el.scrollHeight;
    }
  }, [follows, lines.length, lastLine]);

  return (
    <div className="messages-log" ref={scrollRef} data-testid="messages-log">
      {lines.length === 0 ? null : (
        <div className="log-lines">
          {lines.map((text, index) => <div key={index} className="log-line mono">{text}</div>)}
        </div>
      )}
    </div>
  );
}

function ErrorCards({ items }: { items: ErrorItem[] }) {
  return (
    <div className="messages-log" data-testid="messages-errors">
      <div className="error-cards">
        {items.map((item) => (
          <div key={item.id} className="error-card panel">
            <span className={`error-card-icon ${item.isError ? "tone-danger" : "tone-warning"}`}>
              <Symbol name={item.isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"} size={18} />
            </span>
            <div className="error-card-body">
              <span className="callout w-semibold">{item.isError ? t("错误") : t("警告")}</span>
              <span className="log-line mono">{item.text}</span>
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}

/** Console page — port of MessagesView (tabs, search, watermark clear, follow auto-scroll, footer). */
export function MessagesPage({ status }: PageProps) {
  const [source, setSource] = useState<Source>("console");
  const [query, setQuery] = useState("");
  const [follows, setFollows] = useState(true);
  // Watermarks allow clearing current history without hiding future incoming messages.
  const [clearedLogSeq, setClearedLogSeq] = useState<number>(0);
  const [clearedLogCount, setClearedLogCount] = useState<number>(0);
  const [clearedEventSeq, setClearedEventSeq] = useState<number>(0);

  const visibleConsoleLines = useMemo(
    () => selectVisibleConsoleLines(status.logs, status.logSeq, clearedLogSeq, clearedLogCount),
    [status.logs, status.logSeq, clearedLogSeq, clearedLogCount],
  );

  const visibleEvents = useMemo(
    () => status.events.filter((ev) => ev.seq > clearedEventSeq),
    [status.events, clearedEventSeq],
  );

  const eventLines = useMemo(
    () => visibleEvents.map(formatEventLine),
    [visibleEvents],
  );

  const errorItems = useMemo<ErrorItem[]>(
    () => selectErrorItems(visibleConsoleLines, visibleEvents),
    [visibleConsoleLines, visibleEvents],
  );

  const needle = query.trim().toLowerCase();
  const currentLines = source === "console" ? visibleConsoleLines : eventLines;
  const filteredLines = useMemo(
    () => currentLines.filter((text) => needle === "" || text.toLowerCase().includes(needle)),
    [currentLines, needle],
  );
  const filteredErrors = useMemo(
    () => errorItems.filter((item) => needle === "" || item.text.toLowerCase().includes(needle)),
    [errorItems, needle],
  );

  const totalCount = source === "errors" ? errorItems.length : currentLines.length;
  const matchCount = source === "errors" ? filteredErrors.length : filteredLines.length;
  const summary = needle === ""
    ? t("%d 条消息").replace("%d", String(totalCount))
    : t("找到 %d 条 · 共 %d 条").replace("%d", String(matchCount)).replace("%d", String(totalCount));
  const empty = matchCount === 0;

  const clearCurrent = () => {
    if (source === "console") {
      setClearedLogSeq(status.logSeq);
      setClearedLogCount(status.logs.length);
    } else if (source === "events") {
      const maxSeq = status.events.reduce((max, ev) => Math.max(max, ev.seq), clearedEventSeq);
      setClearedEventSeq(maxSeq);
    }
  };

  return (
    <div className="messages">
      <div className="messages-top">
        <div className="messages-tabs-wrap">
          <Segmented
            label={t("消息来源")}
            value={source}
            options={[
              { value: "console" as Source, label: t("机器人输出") },
              { value: "errors" as Source, label: t("错误与警告") },
              { value: "events" as Source, label: t("应用事件") },
            ]}
            onChange={setSource}
          />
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
              <button type="button" className={`btn${follows ? " accent-text" : ""}`} data-testid="messages-follow" title={follows ? t("暂停自动滚动；仍继续接收消息") : t("滚动到最新消息")} onClick={() => setFollows(!follows)}>
                <Symbol name={follows ? "pause" : "arrow.down.to.line"} size={12} weight="medium" />{follows ? t("正在跟随") : t("继续跟随")}
              </button>
              <button type="button" className="btn" data-testid="messages-clear" disabled={currentLines.length === 0} onClick={clearCurrent}><Symbol name="trash" size={12} weight="medium" />{t("清空")}</button>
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
        ) : source === "errors" ? (
          <ErrorCards items={filteredErrors} />
        ) : (
          <LogLines lines={filteredLines} follows={follows} />
        )}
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
