import { LocateFixed, Plus } from "lucide-react";
import type * as React from "react";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { ErrorText, RowText, SettingsRow } from "./settings-layout";

export type MapCenter = { lat: number; lon: number };

/** A zone being placed, before it is saved. */
export type Draft = { lat: number; lon: number; radiusM: number };

/** The radius a new zone starts with, in meters. */
export const DEFAULT_ZONE_RADIUS_M = 500;

/** The radii offered for a new zone, in meters. */
export const ZONE_RADII_M = [100, 200, 500, 1000, 2000, 5000];

export const formatRadius = (radiusM: number) =>
  radiusM < 1000 ? `${radiusM} m` : `${radiusM / 1000} km`;

/** A zone being placed at `at`, keeping the radius already chosen for the one being placed. */
export function draftAt(at: MapCenter, previous: Draft | null): Draft {
  return { lat: at.lat, lon: at.lon, radiusM: previous?.radiusM ?? DEFAULT_ZONE_RADIUS_M };
}

/** What "Add zone at map center" needs from the MapLibre map (its `Map` has both). */
export type CenterSource = {
  stop(): unknown;
  getCenter(): { lat: number; lng: number };
};

/**
 * The center the map shows now. A pan or zoom may still be easing (keyboard pans and flings
 * coast), so the motion is stopped first: the crosshair, the draft and the saved zone then all
 * sit at the same place. Never a center remembered from an earlier `moveend`.
 */
export function settledCenter(map: CenterSource): MapCenter {
  map.stop();
  const { lat, lng } = map.getCenter();
  return { lat, lon: lng };
}

/**
 * Small buttons on desktop, as in the mockup; on phones they keep the default size (44 px, 15 px
 * text).
 */
export const ROW_BUTTON =
  "sm:min-h-9 sm:gap-1.5 sm:rounded-[10px] sm:px-3 sm:text-sm sm:has-[>svg]:px-2.5";

/** Form fields in Settings: 44 px tall on phones, 36 px from `sm` up. */
export const FIELD = "h-11 rounded-[10px] border bg-background px-3 sm:h-9";

/**
 * Ways to place a zone without clicking the map: at the map's center (pan it with the arrow
 * keys first), or at the device's location. Both start a draft that "Add zone" then saves.
 */
export function ZoneActions({
  map,
  locating,
  canLocate,
  onAddAtCenter,
  onLocate,
  className,
}: {
  /** The live map; null until it has loaded, or when the browser can't show it. */
  map: CenterSource | null;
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
        disabled={!map}
        onClick={() => map && onAddAtCenter(settledCenter(map))}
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

/**
 * The zone being placed: radius, Add zone and Cancel. It comes after the buttons that start a
 * draft, so Tab moves on to it; `focusOnMount` (a draft started from one of those buttons)
 * puts focus on the radius at once. The parent changes the row's `key` for each such start,
 * so a second press focuses it again.
 */
export function ZoneDraftRow({
  draft,
  focusOnMount,
  saving,
  error,
  onRadius,
  onSave,
  onCancel,
}: {
  draft: Draft;
  focusOnMount: boolean;
  saving: boolean;
  error: string | null;
  onRadius: (radiusM: number) => void;
  onSave: () => void;
  onCancel: () => void;
}) {
  return (
    <SettingsRow className="bg-accent/60">
      <RowText label="New zone" description="Shown solid on the map. Pick a radius, then add it." />
      <div className="flex flex-wrap items-center gap-2">
        <label className="flex items-center gap-2 text-sm font-semibold">
          Radius
          <select
            className={FIELD}
            value={draft.radiusM}
            // biome-ignore lint/a11y/noAutofocus: focus follows the button that started the draft
            autoFocus={focusOnMount}
            // Typed by hand: tests compile this file without the DOM library.
            onChange={(e) => onRadius(Number((e.target as unknown as { value: string }).value))}
          >
            {ZONE_RADII_M.map((r) => (
              <option key={r} value={r}>
                {formatRadius(r)}
              </option>
            ))}
          </select>
        </label>
        <Button className={ROW_BUTTON} disabled={saving} onClick={onSave}>
          Add zone
        </Button>
        <Button variant="ghost" className={ROW_BUTTON} onClick={onCancel}>
          Cancel
        </Button>
      </div>
      {error && <ErrorText className="basis-full">{error}</ErrorText>}
    </SettingsRow>
  );
}

/**
 * The end of the Privacy zones card: the buttons that start a draft, then the draft itself,
 * in that order so keyboard focus moves forward into the new controls.
 */
export function ZoneControls({
  actions,
  draft,
  draftKey,
}: {
  actions: React.ComponentProps<typeof ZoneActions>;
  draft: React.ComponentProps<typeof ZoneDraftRow> | null;
  /** Changes each time a button starts a draft, remounting the row so it takes focus. */
  draftKey: number;
}) {
  return (
    <>
      <SettingsRow>
        <ZoneActions {...actions} />
      </SettingsRow>
      {draft && <ZoneDraftRow key={draftKey} {...draft} />}
    </>
  );
}
