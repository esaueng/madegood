import type { ReactNode } from "react";
import type { Metric } from "@/components/ui/metric-value";
import { cn } from "@/lib/utils";

export type Bar = {
  key: string;
  /** The tick under the bar ("J", "W23", "2027"). */
  tick: string;
  /** The full name screen readers hear ("June 2027"). */
  name: string;
  /** In display units; 0 draws no bar, and null means unknown (no bar, read as `unknown`). */
  value: number | null;
};

const BAR_COLOR: Record<Metric, string> = {
  distance: "bg-metric-distance",
  time: "bg-metric-time",
  speed: "bg-metric-speed",
  heart: "bg-metric-heart",
};

const CAPTION_COLOR: Record<Metric, string> = {
  distance: "text-metric-distance",
  time: "text-metric-time",
  speed: "text-metric-speed",
  heart: "text-metric-heart",
};

/** A round axis maximum at or above `max`, in four steps of 1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6 or 8 times a power of ten. */
export function niceMax(max: number): number {
  if (!(max > 0)) return 1;
  const step = max / 4;
  const power = 10 ** Math.floor(Math.log10(step));
  const nice = [1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10].find((k) => k * power >= step - 1e-9) ?? 10;
  return nice * power * 4;
}

const tickText = (value: number) =>
  Number.isInteger(value) ? String(value) : String(Number(value.toFixed(2)));

/**
 * A small bar chart in one metric's color, with its tick labels in HTML so they keep their
 * size on phones. Screen readers get the values as a list instead of the bars.
 */
export function BarChart({
  title,
  metric,
  unit,
  bars,
  format,
  summary,
  action,
  unknown = "No data",
  height = 140,
  className,
}: {
  title: ReactNode;
  metric: Metric;
  /** The axis unit, shown with the top tick ("nm", "h"). */
  unit: string;
  bars: Bar[];
  /** A value with its unit, for screen readers and tooltips. */
  format: (value: number) => string;
  summary?: ReactNode;
  action?: ReactNode;
  /** How a bar with an unknown value reads ("No 10 s speed"), never as zero. */
  unknown?: string;
  height?: number;
  className?: string;
}) {
  const max = niceMax(Math.max(0, ...bars.map((b) => b.value ?? 0)));
  const describe = (bar: Bar) => `${bar.name}: ${bar.value === null ? unknown : format(bar.value)}`;
  const ticks = [4, 3, 2, 1, 0].map((i) => (max * i) / 4);
  return (
    <figure className={cn("m-0 min-w-0", className)}>
      <figcaption className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <span className={cn("text-[15px] font-semibold", CAPTION_COLOR[metric])}>{title}</span>
        {action}
        {summary && <span className="w-full text-sm text-muted-foreground">{summary}</span>}
      </figcaption>
      <ul className="sr-only">
        {bars.map((bar) => (
          <li key={bar.key}>{describe(bar)}</li>
        ))}
      </ul>
      <div className="mt-3 grid grid-cols-[1fr_auto] gap-x-2" aria-hidden="true">
        <div className="relative" style={{ height }}>
          {ticks.map((tick) => (
            <div
              key={tick}
              className="absolute inset-x-0 border-t border-border/70"
              style={{ top: `${(1 - tick / max) * 100}%` }}
            />
          ))}
          <div className="absolute inset-0 flex items-end gap-[6%] px-[2%]">
            {bars.map((bar) => (
              <div
                key={bar.key}
                className={cn("min-w-0 flex-1 rounded-t-[4px]", BAR_COLOR[metric])}
                style={{ height: `${Math.min(100, ((bar.value ?? 0) / max) * 100)}%` }}
                title={describe(bar)}
                data-value={bar.value ?? "unknown"}
              />
            ))}
          </div>
        </div>
        <div
          className="relative w-12 text-right text-xs tabular-nums text-muted-foreground"
          style={{ height }}
        >
          {ticks.map((tick, i) => (
            <span
              key={tick}
              className="absolute right-0 -translate-y-1/2 whitespace-nowrap"
              style={{ top: `${(1 - tick / max) * 100}%` }}
            >
              {tickText(tick)}
              {i === 0 && ` ${unit}`}
            </span>
          ))}
        </div>
        <div className="flex gap-[6%] px-[2%] pt-1.5 text-xs text-muted-foreground">
          {bars.map((bar) => (
            <span key={bar.key} className="min-w-0 flex-1 whitespace-nowrap text-center">
              {bar.tick}
            </span>
          ))}
        </div>
      </div>
    </figure>
  );
}
