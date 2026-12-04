import { useSyncExternalStore } from "react";

/**
 * How the session page lays out its map and panel (Night Water, with Instrument's split view
 * for small laptops):
 * - "panel" (1100 px and wider): a full-bleed map with the panel floating over its left side;
 * - "split" (900 to 1100 px): a sticky map on the left, the panel in a column on the right;
 * - "sheet" (below 900 px): a 52vh map with the panel as a sheet over its bottom edge.
 * The layout itself is CSS (`min-[900px]:`, `min-[1100px]:`); these constants keep the map's
 * padding and the sheet's behavior in step with it.
 */
export type SessionLayout = "panel" | "split" | "sheet";

export const SPLIT_MIN_WIDTH = 900;
export const PANEL_MIN_WIDTH = 1100;
/** The panel's width in the panel and split layouts, px. */
export const PANEL_WIDTH = 420;
/** The floating panel's inset from the map's edges, px. */
export const PANEL_INSET = 16;
/** How far the phone sheet overlaps the map's bottom edge, px. */
export const SHEET_OVERLAP = 28;

export function sessionLayoutFor(width: number): SessionLayout {
  if (width >= PANEL_MIN_WIDTH) return "panel";
  if (width >= SPLIT_MIN_WIDTH) return "split";
  return "sheet";
}

export type MapPadding = { top: number; right: number; bottom: number; left: number };

/** Room around the route on every side, px. */
const ROUTE_MARGIN = 40;
/** The column of 44 px map controls at the top right, with its 16 px inset. */
const CONTROLS = 44 + 16;

/**
 * `fitBounds` padding so the route clears what sits over the map: the floating panel on the
 * left, the controls on the right, and the phone sheet's overlap plus the legend at the bottom.
 */
export function mapPadding(layout: SessionLayout): MapPadding {
  const base = { top: ROUTE_MARGIN, right: ROUTE_MARGIN + CONTROLS, bottom: ROUTE_MARGIN + 32 };
  switch (layout) {
    case "panel":
      return { ...base, left: PANEL_INSET + PANEL_WIDTH + ROUTE_MARGIN };
    case "split":
      return { ...base, left: ROUTE_MARGIN };
    case "sheet":
      // Narrow maps: smaller margins, and the sheet covers the bottom SHEET_OVERLAP px.
      return { top: 24, right: 24 + CONTROLS - 4, bottom: SHEET_OVERLAP + 56, left: 24 };
  }
}

/** The media queries behind the layouts, matching the CSS's `min-[900px]` and `min-[1100px]`. */
export const QUERIES = {
  panel: `(min-width: ${PANEL_MIN_WIDTH}px)`,
  split: `(min-width: ${SPLIT_MIN_WIDTH}px)`,
} as const;

// Typed here rather than from the DOM library, so tests that render the page's components
// type-check (and run) without a window.
type MediaList = {
  matches: boolean;
  addEventListener(type: "change", listener: () => void): void;
  removeEventListener(type: "change", listener: () => void): void;
};
const matchMedia = (query: string): MediaList | null => {
  const match = (globalThis as { matchMedia?: (query: string) => MediaList }).matchMedia;
  return typeof match === "function" ? match.call(globalThis, query) : null;
};

function currentLayout(): SessionLayout {
  if (matchMedia(QUERIES.panel)?.matches ?? true) return "panel";
  if (matchMedia(QUERIES.split)?.matches) return "split";
  return "sheet";
}

function subscribe(onChange: () => void): () => void {
  const lists = Object.values(QUERIES).flatMap((q) => matchMedia(q) ?? []);
  for (const list of lists) list.addEventListener("change", onChange);
  return () => {
    for (const list of lists) list.removeEventListener("change", onChange);
  };
}

/** The current layout, following the same breakpoints as the CSS. */
export const useSessionLayout = (): SessionLayout =>
  useSyncExternalStore(subscribe, currentLayout, () => "panel");

/** A keydown target such as `document`, typed without the DOM library. */
export type KeyTarget = {
  addEventListener(type: "keydown", listener: (event: KeyEventLike) => void): void;
  removeEventListener(type: "keydown", listener: (event: KeyEventLike) => void): void;
};
type KeyEventLike = { key?: string; defaultPrevented?: boolean };

/** The page's document, or null outside a browser. */
export const documentTarget = (): KeyTarget | null =>
  (globalThis as { document?: KeyTarget }).document ?? null;

/**
 * Calls `onEscape` for every Escape pressed on `target` that nothing else handled (a menu that
 * closes on Escape calls preventDefault or stops it first). Returns the cleanup.
 */
export function listenForEscape(target: KeyTarget | null, onEscape: () => void): () => void {
  if (!target) return () => {};
  const listener = (event: KeyEventLike) => {
    if (event.key === "Escape" && !event.defaultPrevented) onEscape();
  };
  target.addEventListener("keydown", listener);
  return () => target.removeEventListener("keydown", listener);
}
