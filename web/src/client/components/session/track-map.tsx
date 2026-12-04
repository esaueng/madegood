import "maplibre-gl/dist/maplibre-gl.css";
import type { StyleSpecification } from "maplibre-gl";
import workerUrl from "maplibre-gl/dist/maplibre-gl-worker.mjs?worker&url";
import { useEffect, useMemo, useRef, useState } from "react";
import MapGL, { Layer, type MapRef, Marker, Source } from "react-map-gl/maplibre";
import type { Units } from "@/lib/domain";
import { isMapUnavailableError } from "@/lib/map-support";
import { isUserMove, RouteRefit } from "@/lib/route-refit";
import type { MapPadding } from "@/lib/session-layout";
import { bounds, type Fix, type SpeedRange, speedLines, type Track } from "@/lib/track";
import { SPEED_SCALE, SPEED_UNKNOWN_COLOR, trackSourceOptions } from "./colors";
import { MapControls, MapFrame, MapLegend } from "./map-chrome";

// OpenStreetMap raster tiles with the OpenSeaMap seamark overlay as an option (PLAN §2:
// Protomaps in R2 replaces the base tiles later). Neither is an official chart, so the
// map always carries "Not for navigation".
const OSM_ATTRIBUTION =
  '© <a href="https://www.openstreetmap.org/copyright" target="_blank" rel="noreferrer">OpenStreetMap</a> contributors';
const SEAMARK_ATTRIBUTION =
  'Seamarks © <a href="https://www.openseamap.org" target="_blank" rel="noreferrer">OpenSeaMap</a> contributors';

export const mapStyle = (seamarks: boolean): StyleSpecification => ({
  version: 8,
  sources: {
    osm: {
      type: "raster",
      tiles: ["https://tile.openstreetmap.org/{z}/{x}/{y}.png"],
      tileSize: 256,
      maxzoom: 19,
      attribution: OSM_ATTRIBUTION,
    },
    ...(seamarks
      ? {
          seamarks: {
            type: "raster" as const,
            tiles: ["https://tiles.openseamap.org/seamark/{z}/{x}/{y}.png"],
            tileSize: 256,
            maxzoom: 18,
            attribution: SEAMARK_ATTRIBUTION,
          },
        }
      : {}),
  },
  layers: [
    { id: "osm", type: "raster", source: "osm" },
    ...(seamarks ? [{ id: "seamarks", type: "raster" as const, source: "seamarks" }] : []),
  ],
});

const colorExpression = [
  "match",
  ["get", "bin"],
  ...SPEED_SCALE.flatMap((color, bin) => [bin, color]),
  SPEED_UNKNOWN_COLOR,
] as unknown as string;

/**
 * The full-size session map. It fills its container (the page sizes it for each layout) and
 * fits the route inside `padding`, so the route clears the floating panel and the controls.
 * When the browser can't draw it (no WebGL 2) it calls `onUnavailable`, and the page shows
 * the compact MapFallback in its place.
 */
export default function TrackMap({
  track,
  speedRange,
  cursor,
  isOwner,
  units,
  padding,
  onUnavailable,
}: {
  track: Track;
  speedRange: SpeedRange | null;
  cursor: Fix | null;
  isOwner: boolean;
  units: Units;
  padding: MapPadding;
  onUnavailable: () => void;
}) {
  const map = useRef<MapRef>(null);
  const [seamarks, setSeamarks] = useState(false);
  const style = useMemo(() => mapStyle(seamarks), [seamarks]);
  const lines = useMemo(() => speedLines(track, speedRange), [track, speedRange]);
  const box = useMemo(() => bounds(track.fixes), [track]);
  const start = track.fixes[0];
  const end = track.fixes.at(-1);

  // Refit the route when the container changes size: across a breakpoint (new padding) or
  // within one (a resized window). Debounced, and never once the person has panned or zoomed.
  const latest = useRef({ box, padding });
  latest.current = { box, padding };
  const refit = useMemo(
    () =>
      new RouteRefit(() => {
        const { box: b, padding: p } = latest.current;
        if (b) map.current?.fitBounds(b, { padding: p, maxZoom: 16, duration: 0 });
      }),
    [],
  );
  const observer = useRef<ResizeObserver | null>(null);
  useEffect(
    () => () => {
      observer.current?.disconnect();
      refit.dispose();
    },
    [refit],
  );
  // The first fit is the initial view state's; later padding changes ask for a refit.
  const fittedPadding = useRef(padding);
  useEffect(() => {
    const previous = fittedPadding.current;
    fittedPadding.current = padding;
    if (
      previous.top !== padding.top ||
      previous.right !== padding.right ||
      previous.bottom !== padding.bottom ||
      previous.left !== padding.left
    ) {
      refit.request();
    }
  }, [padding, refit]);
  const watchSize = () => {
    const container = map.current?.getContainer();
    if (!container || observer.current || typeof ResizeObserver === "undefined") return;
    let size = `${container.clientWidth}x${container.clientHeight}`;
    observer.current = new ResizeObserver(() => {
      const next = `${container.clientWidth}x${container.clientHeight}`;
      if (next === size) return;
      size = next;
      refit.request();
    });
    observer.current.observe(container);
  };

  if (!box) return null;
  return (
    <MapFrame
      map={
        <MapGL
          ref={map}
          workerUrl={workerUrl}
          onError={(event) => {
            if (isMapUnavailableError(event.error)) onUnavailable();
            else console.error(event.error);
          }}
          initialViewState={{ bounds: box, fitBoundsOptions: { padding, maxZoom: 16 } }}
          onLoad={watchSize}
          onMoveStart={(event) => {
            if (isUserMove(event)) refit.markUserMoved();
          }}
          mapStyle={style}
          style={{ position: "absolute", inset: 0 }}
          attributionControl={{ compact: true }}
          dragRotate={false}
          touchPitch={false}
        >
          <Source id="track" type="geojson" data={lines} {...trackSourceOptions(isOwner)}>
            <Layer
              id="track-casing"
              type="line"
              layout={{ "line-join": "round", "line-cap": "round" }}
              paint={{ "line-color": "#ffffff", "line-width": 6, "line-opacity": 0.8 }}
            />
            <Layer
              id="track-line"
              type="line"
              layout={{ "line-join": "round", "line-cap": "round" }}
              paint={{ "line-color": colorExpression, "line-width": 3.5 }}
            />
          </Source>
          {start && (
            <Marker longitude={start.lon} latitude={start.lat}>
              <span
                title="Start"
                className="block size-3.5 rounded-full border-[3px] border-emerald-600 bg-white shadow"
              />
            </Marker>
          )}
          {end && end !== start && (
            <Marker longitude={end.lon} latitude={end.lat}>
              <span
                title="Finish"
                className="block size-3.5 rounded-[3px] border-[3px] border-metric-heart bg-white shadow"
              />
            </Marker>
          )}
          {cursor && (
            <Marker longitude={cursor.lon} latitude={cursor.lat}>
              <span className="block size-4 rounded-full border-[3px] border-white bg-primary shadow-md" />
            </Marker>
          )}
        </MapGL>
      }
      controls={
        <MapControls
          onZoomIn={() => {
            refit.markUserMoved();
            map.current?.zoomIn();
          }}
          onZoomOut={() => {
            refit.markUserMoved();
            map.current?.zoomOut();
          }}
          seamarks={seamarks}
          onSeamarksChange={setSeamarks}
        />
      }
      legend={speedRange ? <MapLegend range={speedRange} units={units} /> : null}
    />
  );
}
