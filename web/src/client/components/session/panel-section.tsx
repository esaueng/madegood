import { type ComponentProps, type ReactNode, useId } from "react";
import { cn } from "@/lib/utils";

/** Reads a finite number out of free-form summary JSON. */
export const num = (value: unknown): number | null =>
  typeof value === "number" && Number.isFinite(value) ? value : null;

/**
 * One section of the session panel, divided from the last by a hairline. `count` sits at the
 * heading's end in muted text ("Tacks and gybes · 18").
 */
export function PanelSection({
  title,
  count,
  children,
  className,
  ...props
}: {
  title: ReactNode;
  count?: number;
  children: ReactNode;
  className?: string;
} & Omit<ComponentProps<"section">, "title">) {
  const id = useId();
  return (
    <section
      aria-labelledby={id}
      className={cn("border-t px-4 py-[18px] min-[900px]:px-[22px] min-[900px]:py-5", className)}
      {...props}
    >
      <h2 id={id} className="mb-3 flex items-baseline justify-between gap-2 text-[17px] font-bold">
        <span>{title}</span>
        {count !== undefined && (
          <small className="text-[13px] font-semibold text-muted-foreground tabular-nums">
            {count}
          </small>
        )}
      </h2>
      {children}
    </section>
  );
}

/** A captioned value that isn't a single number and unit (a direction, an angle). */
export function Fact({ label, value }: { label: ReactNode; value: ReactNode }) {
  return (
    <div className="min-w-0">
      <dt className="text-[13px] font-semibold leading-tight text-muted-foreground">{label}</dt>
      <dd className="mt-0.5 font-rounded text-[17px] font-bold tabular-nums">{value}</dd>
    </div>
  );
}
