// Shared UI primitives mirroring DSStyle.swift (DSActionStyle / DSPanel / DSSegmentedControl) and
// hand-drawn SVG icons standing in for the SF Symbols used by the SwiftUI screens.
import type { ButtonHTMLAttributes, ReactNode } from "react";
import { useEffect } from "react";
import { createPortal } from "react-dom";

export type IconName =
  | "flag" | "steeringwheel" | "network" | "gamecontroller" | "desktopcomputer" | "stethoscope" | "video" | "terminal"
  | "questionmark.circle" | "gearshape" | "checkmark.circle.fill" | "minus.circle" | "circle" | "checkmark.circle"
  | "exclamationmark.octagon.fill" | "exclamationmark.triangle.fill" | "circle.inset.filled"
  | "antenna.radiowaves.left.and.right.slash" | "play.circle" | "play.fill" | "stop.fill" | "arrow.clockwise" | "power" | "star" | "pip";

const PATHS: Record<IconName, ReactNode> = {
  flag: <><path d="M5 21V4m0 0c5-4 9 4 15 0v10c-6 4-10-4-15 0" /></>,
  steeringwheel: <><circle cx="12" cy="12" r="9" /><circle cx="12" cy="12" r="2.6" /><path d="M3.3 10.5 9.6 11.2M20.7 10.5 14.4 11.2M12 14.6V21" /></>,
  network: <><rect x="3" y="13" width="7" height="7" rx="1.5" /><rect x="14" y="13" width="7" height="7" rx="1.5" /><rect x="8.5" y="3" width="7" height="7" rx="1.5" /><path d="M12 10v3M7 16.5h10" /></>,
  gamecontroller: <><path d="M7 8h10a4 4 0 0 1 3.9 3.1l1 5.1a2.3 2.3 0 0 1-4 1.9L16.2 16H7.8l-1.7 2.1a2.3 2.3 0 0 1-4-1.9l1-5.1A4 4 0 0 1 7 8Z" /><path d="M8 11v3M6.5 12.5h3M15.5 11.5h.01M17.5 13.5h.01" /></>,
  desktopcomputer: <><rect x="3" y="4" width="18" height="12" rx="2" /><path d="M8 20h8M12 16v4" /></>,
  stethoscope: <><path d="M5 3v5a4 4 0 0 0 8 0V3M9 12v3a5 5 0 0 0 10 0v-1.5" /><circle cx="19" cy="11" r="2.2" /></>,
  video: <><rect x="3" y="6" width="13" height="12" rx="2" /><path d="m16 10 5-3v10l-5-3" /></>,
  terminal: <><rect x="3" y="4" width="18" height="16" rx="2" /><path d="m7 9 3 3-3 3M12 15h5" /></>,
  "questionmark.circle": <><circle cx="12" cy="12" r="9" /><path d="M9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.7.3-1 .9-1 1.7M12 17h.01" /></>,
  gearshape: <><circle cx="12" cy="12" r="3" /><path d="M12 2.5v2.3M12 19.2v2.3M2.5 12h2.3M19.2 12h2.3M5.3 5.3l1.6 1.6M17.1 17.1l1.6 1.6M18.7 5.3l-1.6 1.6M6.9 17.1l-1.6 1.6" /></>,
  "checkmark.circle.fill": <><circle cx="12" cy="12" r="10" fill="currentColor" stroke="none" /><path d="m8 12 2.8 2.8L16.5 9" stroke="#fff" /></>,
  "minus.circle": <><circle cx="12" cy="12" r="9" /><path d="M8 12h8" /></>,
  circle: <><circle cx="12" cy="12" r="8.5" /></>,
  "checkmark.circle": <><circle cx="12" cy="12" r="9" /><path d="m8 12 2.8 2.8L16.5 9" /></>,
  "exclamationmark.octagon.fill": <><path d="M8.2 3h7.6L21 8.2v7.6L15.8 21H8.2L3 15.8V8.2Z" fill="currentColor" stroke="none" /><path d="M12 7.5v5.5M12 16.5h.01" stroke="#fff" /></>,
  "exclamationmark.triangle.fill": <><path d="M12 3 22 20H2Z" fill="currentColor" stroke="none" /><path d="M12 9v5M12 17h.01" stroke="#fff" /></>,
  "circle.inset.filled": <><circle cx="12" cy="12" r="9" /><circle cx="12" cy="12" r="4" fill="currentColor" stroke="none" /></>,
  "antenna.radiowaves.left.and.right.slash": <><path d="M12 10v11M8 21h8M12 10 4.5 2.5M19.5 2.5 12 10" /><path d="M5.5 9.5a9 9 0 0 1 2-2.9M18.5 9.5a9 9 0 0 0-2-2.9M8.2 12.5a5 5 0 0 1 1.3-2M15.8 12.5a5 5 0 0 0-1.3-2" /></>,
  "play.circle": <><circle cx="12" cy="12" r="9" /><path d="M10 8.5v7l5.5-3.5Z" fill="currentColor" stroke="none" /></>,
  "play.fill": <><path d="M8 5v14l11-7Z" fill="currentColor" stroke="none" /></>,
  "stop.fill": <><rect x="5" y="5" width="14" height="14" rx="2" fill="currentColor" stroke="none" /></>,
  "arrow.clockwise": <><path d="M20 12a8 8 0 1 1-2.3-5.7M20 4v5h-5" /></>,
  power: <><path d="M12 3v8M6.3 6.8a8 8 0 1 0 11.4 0" /></>,
  star: <><path d="m12 3 2.7 5.6 6.1.9-4.4 4.3 1 6.1L12 17l-5.4 2.9 1-6.1L3.2 9.5l6.1-.9Z" /></>,
  pip: <><rect x="3" y="5" width="18" height="14" rx="2" /><rect x="12.5" y="12" width="6" height="4.5" rx="1" fill="currentColor" stroke="none" /></>,
};

export function Icon({ name, className }: { name: IconName; className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      {PATHS[name]}
    </svg>
  );
}

type ButtonProps = ButtonHTMLAttributes<HTMLButtonElement> & { color?: "success" | "danger" | "accent" | "secondary"; prominent?: boolean; icon?: IconName };

const TINT: Record<NonNullable<ButtonProps["color"]>, string> = {
  success: "var(--success)", danger: "var(--danger)", accent: "var(--accent)", secondary: "var(--text-secondary)",
};

/** DSActionStyle */
export function DSButton({ color, prominent, icon, className = "", style, children, ...rest }: ButtonProps) {
  const tinted = color !== undefined;
  return (
    <button {...rest} className={`ds-button ${prominent ? "prominent" : ""} ${tinted ? "tinted" : ""} ${className}`} style={{ ...(tinted ? { ["--tint" as string]: TINT[color!] } : {}), ...style }}>
      {icon && <span className="icon"><Icon name={icon} /></span>}
      {children}
    </button>
  );
}

/** DSPanel */
export function DSPanel({ title, subtitle, trailing, children }: { title: string; subtitle?: string; trailing?: ReactNode; children: ReactNode }) {
  return (
    <section className="ds-panel">
      {title !== "" && (
        <div className="ds-panel-head">
          <div className="titles">
            <span className="ds-panel-title">{title}</span>
            {subtitle && <span className="ds-panel-subtitle">{subtitle}</span>}
          </div>
          {trailing}
        </div>
      )}
      {children}
    </section>
  );
}

/** DSSegmentedControl */
export function DSSegmented<T extends string | number>({ title, value, options, tint, onChange }: {
  title: string; value: T; options: { value: T; label: string }[]; tint?: string; onChange: (value: T) => void;
}) {
  return (
    <div className="ds-segment" role="tablist" aria-label={title}>
      {options.map((option) => {
        const selected = option.value === value;
        return (
          <button key={String(option.value)} role="tab" aria-selected={selected} title={`${title}，${option.label}`}
            className={selected ? (tint ? "selected tinted" : "selected") : ""} style={tint ? ({ "--tint": tint } as React.CSSProperties) : undefined}
            onClick={() => onChange(option.value)}>
            {option.label}
          </button>
        );
      })}
    </div>
  );
}

/** confirmationDialog look-alike (centered sheet with stacked actions). */
export function ConfirmDialog({ title, message, confirmLabel, cancelLabel = "取消", onConfirm, onCancel }: {
  title: string; message: string; confirmLabel: string; cancelLabel?: string; onConfirm: () => void; onCancel: () => void;
}) {
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => { if (event.key === "Escape") onCancel(); };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onCancel]);
  return createPortal(
    <div className="ds-dialog-backdrop" onMouseDown={(event) => { if (event.target === event.currentTarget) onCancel(); }}>
      <div className="ds-dialog" role="alertdialog" aria-modal="true" aria-label={title}>
        <div className="title">{title}</div>
        <div className="message">{message}</div>
        <div className="actions">
          <button className="ds-button destructive" onClick={onConfirm}>{confirmLabel}</button>
          <button className="ds-button" onClick={onCancel}>{cancelLabel}</button>
        </div>
      </div>
    </div>, document.body,
  );
}
