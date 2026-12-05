import type * as React from "react";
import { cn } from "@/lib/utils";

/**
 * MetricValue, as in the app: a caption in the metric's color over a large rounded number with
 * a smaller muted unit ("4.84 nm", "1 h 46 min"). Give it a formatted string from lib/format;
 * the number and unit split here, the same way the app's MetricValue splits them.
 *
 * Each metric keeps its color everywhere (caption, chart line, bar, tile edge); use the
 * matching `text-metric-*` / `bg-metric-*` utilities for those.
 */
export type Metric = "distance" | "time" | "speed" | "heart";

export type MetricSize = "lg" | "default" | "md" | "card";

export type MetricPart = { kind: "number" | "unit"; text: string };

/** A token that reads as a number: digits with separators, a sign, or the "–" placeholder. */
const NUMBER = /^[+\-−–]?(?:\d[\d.,:]*|[.,]\d[\d.,:]*)$|^[–—-]$/;

/**
 * Splits a formatted value into number and unit runs: "4.84 nm" is 4.84 + nm, "1 h 46 min" is
 * 1 + h + 46 + min, "1:02:03" and "–" are one number each. Adjacent unit words join ("km/h",
 * "per 500 m" stays "per" + 500 + "m"). Whitespace between runs is dropped; the renderer puts
 * one space back so screen readers and copy-paste get the original text.
 */
export function splitMetricValue(text: string): MetricPart[] {
  const parts: MetricPart[] = [];
  for (const token of text.trim().split(/\s+/)) {
    if (token === "") continue;
    const kind = NUMBER.test(token) ? "number" : "unit";
    const last = parts.at(-1);
    if (last && last.kind === kind && kind === "unit") last.text = `${last.text} ${token}`;
    else parts.push({ kind, text: token });
  }
  return parts.length > 0 ? parts : [{ kind: "number", text: "–" }];
}

const CAPTION_COLOR: Record<Metric, string> = {
  distance: "text-metric-distance",
  time: "text-metric-time",
  speed: "text-metric-speed",
  heart: "text-metric-heart",
};

const NUMBER_SIZE: Record<MetricSize, string> = {
  lg: "text-[34px]",
  default: "text-[28px]",
  md: "text-[21px]",
  card: "text-[19px]",
};

const UNIT_SIZE: Record<MetricSize, string> = {
  lg: "text-sm",
  default: "text-sm",
  md: "text-sm",
  card: "text-xs",
};

/** The value alone: big rounded tabular numbers and small muted units, on one line. */
export function MetricNumber({
  value,
  size = "default",
  className,
}: {
  value: string;
  size?: MetricSize;
  className?: string;
}) {
  const parts = splitMetricValue(value);
  return (
    <span className={cn("whitespace-nowrap font-rounded tabular-nums", className)}>
      {parts.map((part, i) => (
        // Parts never reorder, so their position is a stable key.
        // biome-ignore lint/suspicious/noArrayIndexKey: see above
        <span key={i}>
          {i > 0 && " "}
          <span
            className={
              part.kind === "number"
                ? cn("font-bold leading-[1.1] tracking-[-0.02em]", NUMBER_SIZE[size])
                : cn("font-semibold text-muted-foreground", UNIT_SIZE[size])
            }
          >
            {part.text}
          </span>
        </span>
      ))}
    </span>
  );
}

/**
 * One captioned metric, as a `<dt>`/`<dd>` pair in a `<div>`: put it inside a `<dl>`, for
 * example `<MetricList>`. Without a `metric` the caption is muted (counts such as Sessions).
 */
export function MetricValue({
  label,
  value,
  metric,
  size = "default",
  className,
}: {
  label: React.ReactNode;
  value: string;
  metric?: Metric;
  size?: MetricSize;
  className?: string;
}) {
  return (
    <div className={cn("min-w-0", className)} data-metric={metric}>
      <dt
        className={cn(
          "text-[13px] font-semibold leading-tight",
          metric ? CAPTION_COLOR[metric] : "text-muted-foreground",
        )}
      >
        {label}
      </dt>
      <dd className="mt-0.5">
        <MetricNumber value={value} size={size} />
      </dd>
    </div>
  );
}

/** A `<dl>` for MetricValues; lay it out with `className` (a grid, usually). */
export function MetricList({ className, ...props }: React.ComponentProps<"dl">) {
  return <dl className={cn("grid gap-4", className)} {...props} />;
}
