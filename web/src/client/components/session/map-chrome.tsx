// What sits on and around the session map, kept apart from track-map.tsx so the page and
// tests can render it without loading MapLibre.

import { Layers, MapPinOff, Minus, Plus } from "lucide-react";
import { type KeyboardEvent, type ReactNode, useId, useRef, useState } from "react";
import { NotForNavigation } from "@/components/ui/not-for-navigation";
import type { Units } from "@/lib/domain";
import { speedUnit, toSpeed } from "@/lib/format";
import { MAP_UNAVAILABLE_MESSAGE } from "@/lib/map-support";
import type { SpeedRange } from "@/lib/track";
import { cn } from "@/lib/utils";
import { SpeedLegend } from "./speed-legend";

/** A 44 px map button (WCAG 2.5.5) on the panel's glass. */
export const mapButton =
  "grid size-11 cursor-pointer place-items-center rounded-[14px] border bg-panel text-foreground shadow-card backdrop-blur-md transition-colors hover:bg-card [&_svg]:size-5";

/**
 * Zoom in, zoom out and layers, top right. The layers button opens a small menu with the
 * OpenSeaMap seamark overlay; Escape closes it and returns focus to the button.
 */
export function MapControls({
  onZoomIn,
  onZoomOut,
  seamarks,
  onSeamarksChange,
}: {
  onZoomIn: () => void;
  onZoomOut: () => void;
  seamarks: boolean;
  onSeamarksChange: (on: boolean) => void;
}) {
  const [open, setOpen] = useState(false);
  const menuId = useId();
  const button = useRef<HTMLButtonElement>(null);
  // The button toggles the menu; Escape closes it and puts focus back on the button. It doesn't
  // close on blur, since Safari doesn't focus a checkbox it clicks.
  const closeOnEscape = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key === "Escape" && open) {
      event.stopPropagation();
      setOpen(false);
      (button.current as { focus(): void } | null)?.focus();
    }
  };
  return (
    <div
      className="absolute top-3 right-3 z-[3] grid justify-items-end gap-2 min-[900px]:top-4 min-[900px]:right-4"
      data-map-controls=""
    >
      <button type="button" className={mapButton} aria-label="Zoom in" onClick={onZoomIn}>
        <Plus aria-hidden />
      </button>
      <button type="button" className={mapButton} aria-label="Zoom out" onClick={onZoomOut}>
        <Minus aria-hidden />
      </button>
      <div className="relative">
        <button
          ref={button}
          type="button"
          className={cn(mapButton, seamarks && "text-accent-foreground")}
          aria-label="Map layers"
          aria-expanded={open}
          aria-controls={menuId}
          onClick={() => setOpen(!open)}
          onKeyDown={closeOnEscape}
        >
          <Layers aria-hidden />
        </button>
        <div
          id={menuId}
          hidden={!open}
          className="absolute top-0 right-[calc(100%+8px)] w-max rounded-[14px] border bg-panel p-1.5 text-sm shadow-card backdrop-blur-md"
        >
          <label className="flex min-h-11 cursor-pointer items-center gap-2.5 rounded-[10px] px-2.5 hover:bg-muted sm:min-h-9">
            <input
              type="checkbox"
              className="size-4 accent-[var(--primary)]"
              checked={seamarks}
              onChange={() => onSeamarksChange(!seamarks)}
              onKeyDown={closeOnEscape}
            />
            Seamarks (OpenSeaMap)
          </label>
        </div>
      </div>
    </div>
  );
}

/** The track colors' key as a pill on the map, clear of the floating panel. */
export function MapLegend({ range, units }: { range: SpeedRange; units: Units }) {
  const unit = speedUnit(units);
  const low = toSpeed(range.low, units).toFixed(1);
  const high = toSpeed(range.high, units).toFixed(1);
  return (
    <div
      role="img"
      aria-label={
        range.high > range.low
          ? `Track colors: speed from ${low} to ${high} ${unit}`
          : `Track color: ${low} ${unit}`
      }
      data-legend=""
      className="absolute bottom-11 left-3 z-[2] rounded-full bg-panel px-2.5 py-1.5 shadow-card backdrop-blur-md min-[900px]:bottom-4 min-[900px]:left-4 min-[900px]:px-3 min-[900px]:py-2 min-[1100px]:left-[452px]"
    >
      <SpeedLegend
        range={range}
        units={units}
        className="text-[13px] font-semibold text-foreground tabular-nums"
        barClassName="w-[90px] flex-none min-[900px]:w-[140px]"
      />
    </div>
  );
}

/**
 * The map's frame: the map itself, then its controls, legend and the "Not for navigation"
 * pill, in that order. The page puts the frame after the panel, so keyboard focus goes
 * through the panel first and then the map and its controls. MapLibre's compact attribution
 * sits above the pill (bottom right; `.session-map` in styles.css).
 */
export function MapFrame({
  map,
  controls,
  legend,
}: {
  map: ReactNode;
  controls: ReactNode;
  legend: ReactNode;
}) {
  return (
    <div className="session-map absolute inset-0 overflow-hidden bg-map-water">
      {map}
      {controls}
      {legend}
      <NotForNavigation
        position="bottom-right"
        className="right-3 bottom-11 min-[900px]:right-4 min-[900px]:bottom-4"
      />
    </div>
  );
}

/**
 * Shown in place of the map when the browser can't draw it (no WebGL 2). It is compact, as it
 * replaces the map rather than filling the map's space, and it has no speed legend, since
 * there is no colored track to explain.
 */
export function MapFallback() {
  return (
    <div
      className="flex items-start gap-3 rounded-[14px] border border-dashed bg-muted/60 p-3.5 text-sm text-muted-foreground"
      data-map-fallback=""
    >
      <MapPinOff className="mt-0.5 size-4 flex-none" aria-hidden />
      <p role="status">{MAP_UNAVAILABLE_MESSAGE}</p>
    </div>
  );
}
