import { Symbol } from "../symbols/Symbol";

/** DSEmptyState: 30pt light symbol, 15/semibold title, centered 12pt detail; `minHeight` before the 20pt padding. */
export function EmptyState({ symbol, title, detail, minHeight = 180 }: {
  symbol: string; title: string; detail?: string; minHeight?: number;
}) {
  return (
    <div className="empty-state" style={{ minHeight: minHeight + 40 }}>
      <span className="empty-icon"><Symbol name={symbol} size={30} weight="light" /></span>
      <span className="empty-title">{title}</span>
      {detail ? <span className="empty-detail secondary">{detail}</span> : null}
    </div>
  );
}
