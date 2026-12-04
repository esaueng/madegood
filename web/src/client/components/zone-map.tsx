import "maplibre-gl/dist/maplibre-gl.css";
import type { StyleSpecification } from "maplibre-gl";
import workerUrl from "maplibre-gl/dist/maplibre-gl-worker.mjs?worker&url";
import { useMemo, useState } from "react";
import MapGL, { Layer, NavigationControl, Source } from "react-map-gl/maplibre";
import { NotForNavigation } from "@/components/ui/not-for-navigation";
import type { PrivacyZone } from "@/lib/api";
import { isMapUnavailableError, MAP_UNAVAILABLE_MESSAGE } from "@/lib/map-support";
import { useDarkTheme } from "@/lib/theme";
import { mapStyle } from "./session/track-map";
import type { Draft } from "./settings/zone-actions";

export type { Draft };

/** A circle as a 64-sided polygon (spherical approximation; ample for display). */
function circle(lat: number, lon: number, radiusM: number): [number, number][] {
  const points: [number, number][] = [];
  const dLat = radiusM / 111_195;
  const dLon = dLat / Math.max(0.01, Math.cos((lat * Math.PI) / 180));
  for (let i = 0; i <= 64; i++) {
    const a = (i / 64) * 2 * Math.PI;
    points.push([lon + dLon * Math.sin(a), lat + dLat * Math.cos(a)]);
  }
  return points;
}

/** Night Water's accent (`--primary`): zones are drawn in it, as in the app. */
const ZONE_COLOR = { light: "#0b5470", dark: "#4aaed4" } as const;

/** The base map, dimmed and desaturated in dark mode so it sits in the dark page. */
function themedStyle(dark: boolean): StyleSpecification {
  const style = mapStyle(false);
  if (!dark) return style;
  return {
    ...style,
    layers: style.layers.map((layer) =>
      layer.type === "raster"
        ? {
            ...layer,
            paint: {
              "raster-brightness-max": 0.72,
              "raster-saturation": -0.35,
              "raster-contrast": 0.05,
            },
          }
        : layer,
    ),
  };
}

export default function ZoneMap({
  zones,
  draft,
  onPick,
  onCenterChange,
}: {
  zones: PrivacyZone[];
  draft: Draft | null;
  onPick: (lat: number, lon: number) => void;
  /** The map's center once it loads and after every pan or zoom, for "Add zone at map center". */
  onCenterChange?: (center: { lat: number; lon: number } | null) => void;
}) {
  const dark = useDarkTheme();
  const style = useMemo(() => themedStyle(dark), [dark]);
  const color = dark ? ZONE_COLOR.dark : ZONE_COLOR.light;
  const [unavailable, setUnavailable] = useState(false);
  const shapes = useMemo(
    () => ({
      type: "FeatureCollection" as const,
      features: [
        ...zones.map((z) => ({ ...z, kind: "saved" })),
        ...(draft ? [{ ...draft, kind: "draft" }] : []),
      ].map((z) => ({
        type: "Feature" as const,
        properties: { kind: z.kind },
        geometry: { type: "Polygon" as const, coordinates: [circle(z.lat, z.lon, z.radiusM)] },
      })),
    }),
    [zones, draft],
  );
  const first = zones[0];
  if (unavailable) {
    return (
      <div className="flex h-72 items-center justify-center border-b bg-muted p-6 text-center text-sm text-muted-foreground sm:h-80">
        <p role="status">
          {MAP_UNAVAILABLE_MESSAGE} Your saved zones still apply. To add one here, choose “Use my
          location”, or open this page in a browser that shows maps.
        </p>
      </div>
    );
  }
  return (
    <div className="relative h-72 overflow-hidden border-b bg-map-water sm:h-80">
      <MapGL
        workerUrl={workerUrl}
        onError={(event) => {
          if (isMapUnavailableError(event.error)) {
            setUnavailable(true);
            onCenterChange?.(null);
          } else console.error(event.error);
        }}
        onLoad={(event) => {
          const c = event.target.getCenter();
          onCenterChange?.({ lat: c.lat, lon: c.lng });
        }}
        onMoveEnd={(event) => {
          const c = event.target.getCenter();
          onCenterChange?.({ lat: c.lat, lon: c.lng });
        }}
        initialViewState={
          first
            ? { latitude: first.lat, longitude: first.lon, zoom: 12 }
            : { latitude: 30, longitude: 0, zoom: 1 }
        }
        mapStyle={style}
        style={{ width: "100%", height: "100%" }}
        attributionControl={{ compact: true }}
        dragRotate={false}
        touchPitch={false}
        cursor="crosshair"
        onClick={(event) => onPick(event.lngLat.lat, event.lngLat.lng)}
      >
        <NavigationControl position="top-right" showCompass={false} />
        <Source id="zones" type="geojson" data={shapes}>
          <Layer
            id="zone-fill"
            type="fill"
            paint={{
              "fill-color": color,
              "fill-opacity": ["match", ["get", "kind"], "draft", 0.32, 0.2],
            }}
          />
          {/* Saved zones are dashed, as in the app; the zone being placed is solid. */}
          <Layer
            id="zone-line"
            type="line"
            filter={["==", ["get", "kind"], "saved"]}
            paint={{ "line-color": color, "line-width": 2, "line-dasharray": [3, 2.5] }}
          />
          <Layer
            id="zone-draft-line"
            type="line"
            filter={["==", ["get", "kind"], "draft"]}
            paint={{ "line-color": color, "line-width": 2.5 }}
          />
        </Source>
      </MapGL>
      {/* The map center, where "Add zone at map center" places a zone. */}
      <span
        aria-hidden
        className="pointer-events-none absolute top-1/2 left-1/2 z-[1] size-5 -translate-x-1/2 -translate-y-1/2 before:absolute before:top-1/2 before:left-0 before:h-0.5 before:w-full before:-translate-y-1/2 before:bg-foreground/70 after:absolute after:top-0 after:left-1/2 after:h-full after:w-0.5 after:-translate-x-1/2 after:bg-foreground/70"
      />
      <NotForNavigation />
    </div>
  );
}
