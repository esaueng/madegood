import { cva } from "class-variance-authority";
import type * as React from "react";
import { cn } from "@/lib/utils";

/**
 * A segmented control, as in the app: a rounded track with the selected segment raised.
 *
 * `<Segmented>` is for a choice made on the page (Units, Week/Month/Year): toggle buttons with
 * `aria-pressed` in a fieldset whose legend names the group. For segments that change the
 * address (History and Statistics), render links yourself inside `segmentedGroup()` with
 * `segmentedItem()` and `aria-current="page"` on the current one.
 */
export const segmentedGroup = ({ className }: { className?: string } = {}) =>
  cn("inline-flex max-w-full rounded-xl border border-border bg-muted p-[3px]", className);

export const segmentedItem = cva(
  "inline-flex min-h-11 cursor-pointer items-center justify-center gap-1.5 rounded-[9px] px-3.5 text-sm font-semibold text-muted-foreground transition-colors hover:text-foreground disabled:pointer-events-none disabled:opacity-50 sm:min-h-[34px] [&_svg]:shrink-0",
  {
    variants: {
      selected: {
        // The raised fill alone is about 1.1:1 against the track, so an accent ring marks the
        // selection (at least 3:1 in both themes, WCAG 1.4.11).
        true: "bg-card text-foreground shadow-[0_1px_3px_rgb(0_0_0/0.16)] ring-[1.5px] ring-primary",
        false: "",
      },
      /** Grow segments to fill the group (Units in a narrow column). */
      fill: { true: "flex-1", false: "" },
    },
    defaultVariants: { selected: false, fill: false },
  },
);

export type SegmentedOption<T extends string> = {
  value: T;
  label: React.ReactNode;
  /** An icon before the label, or in its place with `iconOnly`. */
  icon?: React.ReactNode;
  /** Show only the icon; the label stays as the accessible name and tooltip. */
  iconOnly?: boolean;
  /** The tooltip and accessible name when `label` is not plain text. */
  title?: string;
  disabled?: boolean;
};

export function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
  fill = false,
  className,
  itemClassName,
}: {
  /** The group's accessible name ("Units", "Period"). */
  label: string;
  value: T;
  options: readonly SegmentedOption<T>[];
  onChange: (value: T) => void;
  fill?: boolean;
  className?: string;
  itemClassName?: string;
}) {
  return (
    // A fieldset is the group; its legend is the accessible name.
    <fieldset className={segmentedGroup({ className: cn("m-0 min-w-0", className) })}>
      <legend className="sr-only">{label}</legend>
      {options.map((option) => {
        const selected = option.value === value;
        const name = option.title ?? (typeof option.label === "string" ? option.label : undefined);
        return (
          <button
            key={option.value}
            type="button"
            aria-pressed={selected}
            disabled={option.disabled}
            title={option.iconOnly ? name : undefined}
            className={cn(segmentedItem({ selected, fill }), itemClassName)}
            onClick={() => {
              if (!selected) onChange(option.value);
            }}
          >
            {option.icon}
            {option.iconOnly ? <span className="sr-only">{option.label}</span> : option.label}
          </button>
        );
      })}
    </fieldset>
  );
}
