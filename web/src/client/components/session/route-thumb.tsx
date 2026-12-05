import { Component, type ReactNode } from "react";
import { NotForNavigation } from "@/components/ui/not-for-navigation";
import { SportGlyph } from "@/components/ui/sport-badge";
import { type PreviewStroke, parseRoutePreview, previewStrokes } from "@/lib/route-preview";
import type { ListSession } from "@/lib/session-stats";
import { lonDelta } from "@/lib/track";
import { cn } from "@/lib/utils";
import { SPEED_SCALE, SPEED_UNKNOWN_COLOR } from "./colors";

/** The drawing's coordinate box; the SVG scales it to the card's width. */
const WIDTH = 360;
const HEIGHT = 150;
/** Room left at the bottom for the "Not for navigation" strip. */
const STRIP = 20;
const PAD = 16;

/**
 * A route card's map: the speed-colored route from the session's `preview` as plain SVG (no
 * map library, so the list stays light), or without one a neutral water panel with an
 * outline sized to the session's bounds and the sport glyph. Decorative: the card's text
 * names the session. Always carries the "Not for navigation" strip.
 */
export function RouteThumb({
  session,
  className,
}: {
  session: Pick<ListSession, "sport" | "bounds" | "preview">;
  className?: string;
}) {
  const strokes = thumbStrokes(session.preview);
  return (
    <div
      className={cn("relative h-[150px] overflow-hidden bg-map-water", className)}
      data-thumb={strokes.length > 0 ? "route" : "bounds"}
    >
      {strokes.length > 0 ? (
        <svg
          viewBox={`0 0 ${WIDTH} ${HEIGHT}`}
          preserveAspectRatio="xMidYMid meet"
          className="absolute inset-0 size-full"
          aria-hidden="true"
          focusable="false"
        >
          <g fill="none" strokeLinecap="round" strokeLinejoin="round">
            {/* A casing in the water color keeps crossings readable. */}
            {strokes.map((stroke) => (
              <polyline
                key={`casing ${stroke.points}`}
                points={stroke.points}
                stroke="var(--map-water)"
                strokeWidth={5}
              />
            ))}
            {strokes.map((stroke) => (
              <polyline
                key={stroke.points}
                points={stroke.points}
                stroke={stroke.bin === null ? SPEED_UNKNOWN_COLOR : SPEED_SCALE[stroke.bin]}
                strokeWidth={2.5}
                data-bin={stroke.bin ?? "unknown"}
              />
            ))}
          </g>
        </svg>
      ) : (
        <BoundsPanel sport={session.sport} bounds={session.bounds} />
      )}
      <NotForNavigation variant="strip" />
    </div>
  );
}

/**
 * The preview's strokes in the thumbnail's box, or none when there is no usable preview.
 * Never throws: a preview that fails to decode or project draws the bounds panel instead.
 */
export function thumbStrokes(raw: unknown): PreviewStroke[] {
  try {
    const preview = parseRoutePreview(raw);
    return preview ? previewStrokes(preview, WIDTH, HEIGHT - STRIP, PAD) : [];
  } catch {
    return [];
  }
}

/**
 * RouteThumb that can't take the list down: if drawing the preview fails while rendering,
 * this card alone falls back to the bounds panel.
 */
export class SafeRouteThumb extends Component<
  { session: Pick<ListSession, "sport" | "bounds" | "preview">; className?: string },
  { failed: boolean }
> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  render(): ReactNode {
    const { session, className } = this.props;
    return (
      <RouteThumb
        session={this.state.failed ? { ...session, preview: undefined } : session}
        className={className}
      />
    );
  }
}

/** The bounds' width:height in a local metre frame (longitude the short way), or null. */
export function boundsAspect(bounds: ListSession["bounds"]): number | null {
  if (!bounds) return null;
  const midLat = (bounds.north + bounds.south) / 2;
  const width = Math.abs(lonDelta(bounds.west, bounds.east)) * Math.cos((midLat * Math.PI) / 180);
  const height = bounds.north - bounds.south;
  if (!(width > 0) || !(height > 0)) return null;
  return width / height;
}

function BoundsPanel({
  sport,
  bounds,
}: {
  sport: ListSession["sport"];
  bounds: ListSession["bounds"];
}) {
  const aspect = boundsAspect(bounds);
  // The outline fits in the drawing area at the bounds' proportions, never thinner than 28 px.
  const maxW = WIDTH * 0.6;
  const maxH = HEIGHT - STRIP - 2 * PAD;
  let w = 0;
  let h = 0;
  if (aspect !== null) {
    w = Math.min(maxW, maxH * aspect);
    h = w / aspect;
    w = Math.max(28, w);
    h = Math.max(28, Math.min(maxH, h));
  }
  w = Math.round(w);
  h = Math.round(h);
  const cx = WIDTH / 2;
  const cy = (HEIGHT - STRIP) / 2;
  return (
    <svg
      viewBox={`0 0 ${WIDTH} ${HEIGHT}`}
      preserveAspectRatio="xMidYMid meet"
      className="absolute inset-0 size-full text-muted-foreground"
      aria-hidden="true"
      focusable="false"
    >
      {aspect !== null && (
        <rect
          x={cx - w / 2}
          y={cy - h / 2}
          width={w}
          height={h}
          rx={8}
          fill="none"
          stroke="var(--map-shore)"
          strokeWidth={1.5}
          strokeDasharray="4 4"
          data-bounds-aspect={aspect.toFixed(2)}
        />
      )}
      <g transform={`translate(${cx - 12} ${cy - 12})`} opacity={0.75}>
        <SportGlyph sport={sport} size={24} />
      </g>
    </svg>
  );
}
