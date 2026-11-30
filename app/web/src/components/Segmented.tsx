import type { CSSProperties } from "react";

/** DSSegmentedControl: equal-width text segments on a track; `color` tints the selected segment. */
export function Segmented<T extends string | number>({ options, value, onChange, label, color, disabled }: {
  options: { value: T; label: string }[]; value: T; onChange: (value: T) => void; label: string; color?: string; disabled?: boolean;
}) {
  const style = color ? ({ "--seg-color": color } as CSSProperties) : undefined;
  return (
    <div className="seg" role="group" aria-label={label} style={style}>
      {options.map((option) => {
        const selected = option.value === value;
        return (
          <button key={String(option.value)} type="button" aria-pressed={selected} disabled={disabled}
            className={selected && color ? "tinted" : undefined} onClick={() => onChange(option.value)}>
            {option.label}
          </button>
        );
      })}
    </div>
  );
}
