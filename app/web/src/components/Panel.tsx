import type { ReactNode } from "react";

/** DSPanel: title block (title + optional subtitle), optional trailing accessory on the title row, content. */
export function Panel({ title, subtitle, trailing, children, className }: {
  title?: string; subtitle?: string; trailing?: ReactNode; children?: ReactNode; className?: string;
}) {
  const heading = title ? (
    <div className="panel-heading">
      <h2 className="panel-title">{title}</h2>
      {subtitle ? <p className="panel-subtitle">{subtitle}</p> : null}
    </div>
  ) : null;
  return (
    <section className={className ? `panel ${className}` : "panel"}>
      {trailing ? (
        <div className="panel-title-row">
          {heading}
          {trailing}
        </div>
      ) : heading}
      {children}
    </section>
  );
}
