import { cn } from "@/lib/utils";

/**
 * "Not for navigation" on every map (AGENTS.md). Large maps get a `pill` in a corner; route
 * thumbnails get a full-width `strip` along the bottom edge. Place it inside a `relative`
 * container. It is ordinary text, so screen readers read it with the map.
 *
 * `position` picks the pill's corner; the strip always spans the bottom.
 */
export function NotForNavigation({
  variant = "pill",
  position = "top-left",
  className,
}: {
  variant?: "pill" | "strip";
  position?: "top-left" | "top-right" | "bottom-left" | "bottom-right";
  className?: string;
}) {
  if (variant === "strip") {
    return (
      <span
        className={cn(
          "pointer-events-none absolute inset-x-0 bottom-0 z-[2] whitespace-nowrap bg-nfn px-0.5 py-[3px] text-center text-[10px] font-semibold leading-tight tracking-[0.02em] text-nfn-foreground",
          className,
        )}
      >
        Not for navigation
      </span>
    );
  }
  return (
    <span
      className={cn(
        "pointer-events-none absolute z-[2] inline-flex items-center rounded-full bg-nfn px-2.5 py-1.5 text-xs font-semibold leading-none text-nfn-foreground shadow-sm backdrop-blur-md",
        CORNER[position],
        className,
      )}
    >
      Not for navigation
    </span>
  );
}

const CORNER = {
  "top-left": "top-2 left-2",
  "top-right": "top-2 right-2",
  "bottom-left": "bottom-2 left-2",
  "bottom-right": "bottom-2 right-2",
} as const;
