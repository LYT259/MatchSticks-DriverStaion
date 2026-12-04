// Shared UI primitives mirroring DSStyle.swift (DSActionStyle / DSPanel / DSSegmentedControl) and the
// SF Symbols the SwiftUI screens use: rendered by macOS itself when available, drawn otherwise.
import type { ButtonHTMLAttributes, ReactNode } from "react";
import { useEffect } from "react";
import { createPortal } from "react-dom";
import { useSymbolImage, type SymbolWeight } from "./symbols";

export type IconName =
  | "steeringwheel" | "network" | "gamecontroller" | "desktopcomputer" | "stethoscope" | "video" | "terminal"
  | "questionmark.circle" | "gearshape" | "checkmark.circle.fill" | "minus.circle" | "circle"
  | "exclamationmark.octagon.fill" | "exclamationmark.triangle.fill" | "circle.inset.filled"
  | "antenna.radiowaves.left.and.right.slash" | "play.circle" | "play.fill" | "stop.fill" | "arrow.clockwise" | "power" | "star" | "pip"
  | "point.topleft.down.to.point.bottomright.curvepath" | "wrench.and.screwdriver";

// Stand-ins for platforms without SF Symbols, drawn after the system glyphs on a 24-unit grid.
const PATHS: Record<IconName, ReactNode> = {
  steeringwheel: <><circle cx="12" cy="12" r="9" /><circle cx="12" cy="12" r="2.6" /><path d="M3.3 10.5 9.6 11.2M20.7 10.5 14.4 11.2M12 14.6V21" /></>,
  network: <><circle cx="12" cy="5" r="2.4" /><circle cx="5" cy="19" r="2.4" /><circle cx="19" cy="19" r="2.4" /><path d="M10.8 7.1 6.1 16.9M13.2 7.1l4.7 9.8M7.4 19h9.2" /></>,
  gamecontroller: <><path d="M7 7.5h10a4.5 4.5 0 0 1 4.4 3.5l1 5.4a2.4 2.4 0 0 1-4.2 2L16 17H8l-2.2 1.4a2.4 2.4 0 0 1-4.2-2l1-5.4A4.5 4.5 0 0 1 7 7.5Z" /><path d="M8 10.5v4M6 12.5h4M15.3 11.2h.01M17.8 13.7h.01" /></>,
  "point.topleft.down.to.point.bottomright.curvepath": <><circle cx="6.5" cy="5.5" r="2.1" fill="currentColor" stroke="none" /><circle cx="17.5" cy="18.5" r="3" fill="currentColor" stroke="none" /><path d="M8.7 6.6c4.2 2.3 5.6 5 4.9 8.2-.3 1.5.2 2.3 1.5 2.6" /></>,
  "wrench.and.screwdriver": <><path d="M3.5 6.2 6.2 3.5l4.2 4.2-2.7 2.7zM8.6 10.9l3.8 3.8M13.3 15.6l-1.5 1.5 4.6 4.6c.8.8 2.1.8 2.9 0l.9-.9c.8-.8.8-2.1 0-2.9l-4.6-4.6-.9.9" /><path d="M20.5 5.5a3.8 3.8 0 0 1-5-4.6l1.7 2.2 2.3-.6.6-2.3a3.8 3.8 0 0 1 .4 5.3M14.6 7.9l-9.9 9.9a1.9 1.9 0 0 0 2.7 2.7l9.9-9.9" /></>,
  desktopcomputer: <><rect x="2.5" y="4" width="19" height="12.5" rx="2" /><path d="M8 20.5h8M12 16.5v4" /></>,
  stethoscope: <><path d="M5 3v5.5a4.5 4.5 0 0 0 9 0V3M9.5 13v2.5a5 5 0 0 0 10 0V14" /><circle cx="19.5" cy="11.5" r="2.5" /></>,
  video: <><rect x="2.5" y="6" width="13" height="12" rx="2.5" /><path d="m15.5 10.5 6-3.5v10l-6-3.5" /></>,
  terminal: <><rect x="2.5" y="4" width="19" height="16" rx="2.5" /><path d="m6.5 9 3.5 3.5-3.5 3.5M12.5 16h5" /></>,
  "questionmark.circle": <><circle cx="12" cy="12" r="9" /><path d="M9.4 9.6a2.6 2.6 0 1 1 3.7 2.4c-.8.4-1.1 1-1.1 1.8M12 17h.01" /></>,
  gearshape: <><path d="M12 2.4l2.9 2.5 3.9-.4 1.4 3.6 3.1 2.4-1.3 3.7.2 3.9-3.6 1.4-2.5 3-3.7-1.3-3.9.1L6.8 18l-3.1-2.4L5 11.9l-.2-3.9 3.6-1.4z" /><circle cx="12" cy="12" r="3.2" /></>,
  "checkmark.circle.fill": <><circle cx="12" cy="12" r="10" fill="currentColor" stroke="none" /><path d="m7.5 12.2 3 3 6-6.4" stroke="#fff" /></>,
  "minus.circle": <><circle cx="12" cy="12" r="9" /><path d="M8 12h8" /></>,
  circle: <><circle cx="12" cy="12" r="8.5" /></>,
  "exclamationmark.octagon.fill": <><path d="M8.2 3h7.6L21 8.2v7.6L15.8 21H8.2L3 15.8V8.2Z" fill="currentColor" stroke="none" /><path d="M12 7.5v5.5M12 16.5h.01" stroke="#fff" strokeWidth="2" /></>,
  "exclamationmark.triangle.fill": <><path d="M10.7 4.3a1.5 1.5 0 0 1 2.6 0l8.4 14.4a1.5 1.5 0 0 1-1.3 2.3H3.6a1.5 1.5 0 0 1-1.3-2.3z" fill="currentColor" stroke="none" /><path d="M12 9.5v5M12 17.5h.01" stroke="#fff" strokeWidth="2" /></>,
  "circle.inset.filled": <><circle cx="12" cy="12" r="9" /><circle cx="12" cy="12" r="4.5" fill="currentColor" stroke="none" /></>,
  "antenna.radiowaves.left.and.right.slash": <><path d="M12 9.5V21M8 21h8M18.5 3.5l-13 13M12 9.5 5.5 3" /><path d="M4.6 10.5a10.4 10.4 0 0 1 1.8-3M14.3 6.4c1.6.4 3.1 1.2 4.3 2.3M8.6 14.7a5.6 5.6 0 0 1 .8-2.1M13.6 12.7c.9.4 1.7 1 2.3 1.7" /></>,
  "play.circle": <><circle cx="12" cy="12" r="9" /><path d="M10 8.3v7.4l6-3.7Z" fill="currentColor" stroke="none" /></>,
  "play.fill": <><path d="M7 5.2v13.6a.8.8 0 0 0 1.2.7l11-6.8a.8.8 0 0 0 0-1.4l-11-6.8A.8.8 0 0 0 7 5.2Z" fill="currentColor" stroke="none" /></>,
  "stop.fill": <><rect x="5.5" y="5.5" width="13" height="13" rx="1.8" fill="currentColor" stroke="none" /></>,
  "arrow.clockwise": <><path d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3M19.8 3.6v4.6h-4.6" /></>,
  power: <><path d="M12 3v8M6.3 6.8a8 8 0 1 0 11.4 0" /></>,
  star: <><path d="m12 3.2 2.7 5.5 6.1.9-4.4 4.3 1 6.1-5.4-2.9-5.4 2.9 1-6.1-4.4-4.3 6.1-.9Z" /></>,
  pip: <><rect x="2.5" y="5" width="19" height="14" rx="2.5" /><rect x="12" y="12" width="7" height="4.5" rx="1" fill="currentColor" stroke="none" /></>,
};

/** `size` is the point size SwiftUI gives the symbol, `weight` the weight of the text beside it. */
export function Icon({ name, size, weight = "regular", className }: { name: IconName; size: number; weight?: SymbolWeight; className?: string }) {
  const image = useSymbolImage(name, size, weight);
  if (image) {
    const mask = `url(${image.src})`;
    return <span className={`symbol ${className ?? ""}`} aria-hidden="true" style={{ width: image.w, height: image.h, WebkitMaskImage: mask, maskImage: mask }} />;
  }
  return (
    <svg className={className} viewBox="0 0 24 24" width={size} height={size} fill="none" stroke="currentColor" strokeWidth={1.6} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      {PATHS[name]}
    </svg>
  );
}

type ButtonProps = ButtonHTMLAttributes<HTMLButtonElement> & {
  color?: "success" | "danger" | "accent" | "secondary"; prominent?: boolean; icon?: IconName; iconSize?: number; iconWeight?: SymbolWeight;
};

const TINT: Record<NonNullable<ButtonProps["color"]>, string> = {
  success: "var(--success)", danger: "var(--danger)", accent: "var(--accent)", secondary: "var(--text-secondary)",
};

/** DSActionStyle: the icon and the title sit in a row, centred in the button. */
export function DSButton({ color, prominent, icon, iconSize = 12, iconWeight = "medium", className = "", style, children, ...rest }: ButtonProps) {
  const tinted = color !== undefined;
  return (
    <button {...rest} className={`ds-button ${prominent ? "prominent" : ""} ${tinted ? "tinted" : ""} ${className}`} style={{ ...(tinted ? { ["--tint" as string]: TINT[color!] } : {}), ...style }}>
      <span className="ds-button-label">
        {icon && <Icon name={icon} size={iconSize} weight={iconWeight} />}
        {children}
      </span>
    </button>
  );
}

/** DSPanel */
export function DSPanel({ title, subtitle, trailing, children }: { title: string; subtitle?: string; trailing?: ReactNode; children?: ReactNode }) {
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
export function ConfirmDialog({ title, message, confirmLabel, cancelLabel, onConfirm, onCancel }: {
  title: string; message: string; confirmLabel: string; cancelLabel: string; onConfirm: () => void; onCancel: () => void;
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
          <button className="ds-button destructive" onClick={onConfirm}><span className="ds-button-label">{confirmLabel}</span></button>
          <button className="ds-button" onClick={onCancel}><span className="ds-button-label">{cancelLabel}</span></button>
        </div>
      </div>
    </div>, document.body,
  );
}
