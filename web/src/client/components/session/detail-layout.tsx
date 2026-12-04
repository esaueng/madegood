import { type ReactNode, useEffect, useRef, useState } from "react";
import { documentTarget, listenForEscape, useSessionLayout } from "@/lib/session-layout";
import { cn } from "@/lib/utils";

// The three layouts of lib/session-layout.ts, in CSS. The panel comes first in the document
// and the map after it, at every width, so keyboard focus goes through the panel (back link,
// replay, sections) and then reaches the map and its controls. On phones the map is moved
// above the panel visually only.

const ROOT = cn(
  // Sheet: the map, then the panel as a sheet over its bottom edge; the page scrolls.
  "flex flex-col",
  // Split: a sticky map on the left and the panel in a 420 px column.
  "min-[900px]:grid min-[900px]:grid-cols-[minmax(0,1fr)_420px] min-[900px]:items-start",
  // Panel: a full-bleed map below the top bar with the panel floating over it.
  "min-[1100px]:relative min-[1100px]:block min-[1100px]:h-[calc(100dvh-60px)] min-[1100px]:min-h-[640px] min-[1100px]:overflow-hidden",
);

const PANEL = cn(
  "relative z-10 -mt-7 rounded-t-panel border-t bg-panel shadow-[0_-8px_24px_rgb(0_0_0/0.18)]",
  "[&>section:first-of-type]:border-t-0",
  "min-[900px]:col-start-2 min-[900px]:row-start-1 min-[900px]:mt-0 min-[900px]:min-h-[calc(100dvh-60px)] min-[900px]:rounded-none min-[900px]:border-t-0 min-[900px]:border-l min-[900px]:bg-card min-[900px]:shadow-none",
  "min-[1100px]:absolute min-[1100px]:top-4 min-[1100px]:bottom-4 min-[1100px]:left-4 min-[1100px]:min-h-0 min-[1100px]:w-[420px] min-[1100px]:overflow-y-auto min-[1100px]:overscroll-contain min-[1100px]:rounded-panel min-[1100px]:border min-[1100px]:bg-panel min-[1100px]:shadow-card min-[1100px]:backdrop-blur-xl",
);

/**
 * The phone sheet pulled up over the map: it fills the screen below the top bar. Tailwind's
 * `max-[900px]` is `width < 900px`, the exact complement of `min-[900px]` (`width >= 900px`)
 * and of SPLIT_MIN_WIDTH in lib/session-layout.ts, so the handle, the expanded sheet and the
 * script's layout always agree.
 */
const PANEL_EXPANDED =
  "max-[900px]:fixed max-[900px]:inset-x-0 max-[900px]:top-[60px] max-[900px]:bottom-0 max-[900px]:z-30 max-[900px]:mt-0 max-[900px]:overflow-y-auto max-[900px]:overscroll-contain max-[900px]:rounded-none max-[900px]:bg-card";

const MAP = cn(
  "relative order-first h-[52vh] min-h-80",
  "min-[900px]:sticky min-[900px]:top-[60px] min-[900px]:order-none min-[900px]:col-start-1 min-[900px]:row-start-1 min-[900px]:h-[calc(100dvh-60px)] min-[900px]:min-h-[480px]",
  "min-[1100px]:absolute min-[1100px]:inset-0 min-[1100px]:h-auto min-[1100px]:min-h-0",
);

/**
 * The session page's frame: the panel (`children`) and the map. Without a map (no track, or
 * a browser that can't draw one) the panel is a single centered column.
 *
 * On phones a handle at the top of the sheet expands it over the map; Escape (or the handle)
 * puts it back and returns focus to the handle. While it is expanded the hidden map is inert.
 */
export function SessionDetailLayout({
  map,
  children,
}: {
  map: ReactNode | null;
  children?: ReactNode;
}) {
  const [expanded, setExpanded] = useState(false);
  const handle = useRef<HTMLButtonElement>(null);
  const layout = useSessionLayout();
  const sheetExpanded = expanded && layout === "sheet";
  // The sheet exists on phones only; a window widened past it leaves the expanded state.
  useEffect(() => {
    if (layout !== "sheet") setExpanded(false);
  }, [layout]);
  // Escape collapses the expanded sheet wherever focus is (it may have moved on to the
  // footer), returning focus to the handle.
  useEffect(() => {
    if (!sheetExpanded) return;
    return listenForEscape(documentTarget(), () => {
      setExpanded(false);
      (handle.current as { focus(): void } | null)?.focus();
    });
  }, [sheetExpanded]);

  if (map === null) {
    return (
      <div className="mx-auto w-full max-w-[640px] px-4 py-6 sm:px-6 sm:py-10">
        <aside
          aria-label="Session details"
          className="overflow-hidden rounded-panel border bg-card shadow-card [&>section:first-of-type]:border-t-0"
        >
          {children}
        </aside>
      </div>
    );
  }

  const collapse = () => {
    setExpanded(false);
    // Typed loosely: tests type-check this file without the DOM library.
    (handle.current as { focus(): void } | null)?.focus();
  };
  return (
    <div className={ROOT} data-session-layout="">
      <aside aria-label="Session details" className={cn(PANEL, expanded && PANEL_EXPANDED)}>
        <button
          ref={handle}
          type="button"
          className="-mb-3 flex h-11 w-full cursor-pointer items-start justify-center pt-2.5 min-[900px]:hidden"
          aria-expanded={expanded}
          aria-label={expanded ? "Show the map" : "Expand the details over the map"}
          title={expanded ? "Show the map" : "Expand the details"}
          onClick={() => (expanded ? collapse() : setExpanded(true))}
        >
          <span className="block h-[5px] w-10 rounded-full bg-border" aria-hidden />
        </button>
        {children}
      </aside>
      <div className={MAP} inert={sheetExpanded || undefined} data-session-map="">
        {map}
      </div>
    </div>
  );
}
