import { LocateFixed, Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";

export type MapCenter = { lat: number; lon: number };

/** A zone being placed, before it is saved. */
export type Draft = { lat: number; lon: number; radiusM: number };

/** The radius a new zone starts with, in metres. */
export const DEFAULT_ZONE_RADIUS_M = 500;

/** A zone being placed at `at`, keeping the radius already chosen for the one being placed. */
export function draftAt(at: MapCenter, previous: Draft | null): Draft {
  return { lat: at.lat, lon: at.lon, radiusM: previous?.radiusM ?? DEFAULT_ZONE_RADIUS_M };
}

/**
 * Small buttons on desktop, as in the mockup; on phones they keep the default size (44 px, 15 px
 * text).
 */
export const ROW_BUTTON =
  "sm:min-h-9 sm:gap-1.5 sm:rounded-[10px] sm:px-3 sm:text-sm sm:has-[>svg]:px-2.5";

/**
 * Ways to place a zone without clicking the map: at the map's center (pan it with the arrow
 * keys first), or at the device's location. Both start a draft that "Add zone" then saves.
 */
export function ZoneActions({
  center,
  locating,
  canLocate,
  onAddAtCenter,
  onLocate,
  className,
}: {
  /** Null until the map has loaded, or when the browser can't show it. */
  center: MapCenter | null;
  locating: boolean;
  canLocate: boolean;
  onAddAtCenter: (center: MapCenter) => void;
  onLocate: () => void;
  className?: string;
}) {
  return (
    <div className={cn("flex flex-wrap gap-2", className)}>
      <Button
        variant="secondary"
        className={ROW_BUTTON}
        disabled={!center}
        onClick={() => center && onAddAtCenter(center)}
      >
        <Plus aria-hidden /> Add zone at map center
      </Button>
      <Button
        variant="secondary"
        className={ROW_BUTTON}
        disabled={locating || !canLocate}
        onClick={onLocate}
      >
        <LocateFixed aria-hidden /> {locating ? "Locating…" : "Use my location"}
      </Button>
    </div>
  );
}
