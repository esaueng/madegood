import { useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { MetricList, MetricValue } from "@/components/ui/metric-value";
import type { Sport, Units } from "@/lib/domain";
import { formatDistance, formatDuration, formatSpeed } from "@/lib/format";
import { MANEUVER_TYPES, type Track, type TrackEvent } from "@/lib/track";
import { cn } from "@/lib/utils";
import { Fact, num, PanelSection } from "./panel-section";

/** What the sport section reads of a session (lib/api's Session has it all). */
export type SportSession = {
  sport: Sport;
  summary: Record<string, unknown> | null;
  distanceM: number | null;
};

/**
 * The panel's sport-specific part. It shows only what the API stores (docs/metrics.md, "Where
 * each metric is shown"):
 * - sailing: tacks and gybes from the track's events, and the wind axis and VMG summary;
 * - windsurfing: the speed bests (the windsurf speed categories);
 * - kayak, canoe and SUP: laps, and strokes once the summary carries them;
 * - motorboating: the distance (the trip log, engine time and fuel estimate stay on the iPhone).
 * Laps follow for every sport but motorboating.
 */
export function SportSection({
  session,
  track,
  units,
}: {
  session: SportSession;
  /** The track as this viewer sees it, or null while it loads or without one. */
  track: Track | null;
  units: Units;
}) {
  switch (session.sport) {
    case "sailing": {
      // Allowed sailing fields from the track take precedence (docs/formats.md).
      const summary = num(track?.summary?.windFrom) === null ? session.summary : track?.summary;
      return (
        <>
          {track && <Maneuvers events={track.events} />}
          <SailingWind summary={summary ?? null} units={units} />
          <Laps session={session} units={units} />
        </>
      );
    }
    case "windsurfing":
      return (
        <>
          <SpeedBests session={session} units={units} />
          <Laps session={session} units={units} />
        </>
      );
    case "kayak":
    case "canoe":
    case "sup":
      return (
        <>
          <Strokes session={session} />
          <Laps session={session} units={units} />
        </>
      );
    case "motorboating":
      return <Trip session={session} units={units} />;
  }
}

export const PADDLING_SPORTS: ReadonlySet<Sport> = new Set(["kayak", "canoe", "sup"]);

/** Rows shown before "Show all". */
export const MANEUVERS_COLLAPSED = 6;
/** From this many maneuvers on, the list becomes a table (Instrument's maneuver table). */
export const MANEUVER_TABLE_FROM = 20;

/** The middle value (the mean of the two middle ones for an even count), or null. */
export function median(values: readonly number[]): number | null {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  return sorted.length % 2 === 1
    ? (sorted[mid] as number)
    : ((sorted[mid - 1] as number) + (sorted[mid] as number)) / 2;
}

type Kind = "tack" | "gybe" | "unknown";

const KIND_LABEL: Record<Kind, string> = { tack: "Tack", gybe: "Gybe", unknown: "Tack or gybe" };

const KIND_TAG: Record<Kind, string> = {
  tack: "bg-accent text-accent-foreground",
  gybe: "bg-muted text-metric-speed",
  unknown: "bg-muted text-muted-foreground",
};

// With only the wind's axis known, a crossing is listed as "Tack or gybe" (docs/metrics.md).
const kindOf = (event: TrackEvent): Kind =>
  event.data?.resolved === true ? (event.type === "tack" ? "tack" : "gybe") : "unknown";

function Tag({ kind }: { kind: Kind }) {
  return (
    <span
      className={cn(
        "inline-block rounded-full px-2 py-[5px] text-xs leading-none font-bold whitespace-nowrap",
        KIND_TAG[kind],
      )}
    >
      {KIND_LABEL[kind]}
    </span>
  );
}

const seconds = (value: number | null) => (value === null ? "–" : `${value.toFixed(1)} s`);

function Maneuvers({ events }: { events: TrackEvent[] }) {
  const [showAll, setShowAll] = useState(false);
  const listId = useId();
  const maneuvers = events
    .filter((e) => MANEUVER_TYPES.has(e.type))
    .map((e) => ({
      t: e.t,
      kind: kindOf(e),
      duration: num(e.data?.durationS),
      angle: num(e.data?.angleDeg),
      speedLoss: num(e.data?.speedLossPct),
    }));
  if (maneuvers.length === 0) return null;
  const count = (kind: Kind) => maneuvers.filter((m) => m.kind === kind).length;
  const [tacks, gybes, unknown] = [count("tack"), count("gybe"), count("unknown")];
  const durations = (kind?: Kind) =>
    maneuvers.flatMap((m) =>
      (kind === undefined || m.kind === kind) && m.duration !== null ? [m.duration] : [],
    );
  const medianTack = median(durations("tack"));
  const medianAll = medianTack === null ? median(durations()) : null;
  const shown = showAll ? maneuvers : maneuvers.slice(0, MANEUVERS_COLLAPSED);
  const table = maneuvers.length >= MANEUVER_TABLE_FROM;
  const hasAngle = maneuvers.some((m) => m.angle !== null);
  const hasLoss = maneuvers.some((m) => m.speedLoss !== null);
  return (
    <PanelSection title="Tacks and gybes" count={maneuvers.length} data-section="maneuvers">
      <MetricList className="mb-3 grid-cols-3 gap-2.5">
        {(tacks > 0 || gybes > 0) && (
          <>
            <MetricValue label="Tacks" value={String(tacks)} metric="time" size="md" />
            <MetricValue label="Gybes" value={String(gybes)} metric="speed" size="md" />
          </>
        )}
        {unknown > 0 && <MetricValue label="Wind side unknown" value={String(unknown)} size="md" />}
        {medianTack !== null && (
          <MetricValue label="Median tack" value={seconds(medianTack)} metric="time" size="md" />
        )}
        {medianAll !== null && (
          <MetricValue label="Median duration" value={seconds(medianAll)} metric="time" size="md" />
        )}
      </MetricList>
      {table ? (
        <div className="-mx-1 overflow-x-auto">
          <table id={listId} className="w-full border-collapse text-sm tabular-nums">
            <thead>
              <tr className="text-left text-xs font-semibold tracking-[0.06em] text-muted-foreground uppercase">
                <th scope="col" className="px-1 py-2 font-semibold">
                  #
                </th>
                <th scope="col" className="px-1 py-2 font-semibold">
                  Type
                </th>
                <th scope="col" className="px-1 py-2 font-semibold">
                  Time
                </th>
                <th scope="col" className="px-1 py-2 text-right font-semibold">
                  Duration
                </th>
                {hasAngle && (
                  <th scope="col" className="px-1 py-2 text-right font-semibold">
                    Turn
                  </th>
                )}
                {hasLoss && (
                  <th scope="col" className="px-1 py-2 text-right font-semibold">
                    Loss
                  </th>
                )}
              </tr>
            </thead>
            <tbody>
              {shown.map((m, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: events have no ID and never reorder.
                <tr key={`${m.t}-${i}`} className="border-t">
                  <td className="px-1 py-2 text-muted-foreground">{i + 1}</td>
                  <td className="px-1 py-2">
                    <Tag kind={m.kind} />
                  </td>
                  <td className="px-1 py-2">{formatDuration(m.t)}</td>
                  <td className="px-1 py-2 text-right">{seconds(m.duration)}</td>
                  {hasAngle && (
                    <td className="px-1 py-2 text-right">
                      {m.angle === null ? "–" : `${Math.round(m.angle)}°`}
                    </td>
                  )}
                  {hasLoss && (
                    <td className="px-1 py-2 text-right">
                      {m.speedLoss === null ? "–" : `${Math.round(m.speedLoss)} %`}
                    </td>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      ) : (
        <ul id={listId} className="m-0 list-none p-0">
          {shown.map((m, i) => (
            <li
              // biome-ignore lint/suspicious/noArrayIndexKey: events have no ID and never reorder.
              key={`${m.t}-${i}`}
              className="flex items-center justify-between gap-3 border-t py-2.5 text-[15px] first:border-t-0"
            >
              <span className="flex items-center gap-2 tabular-nums">
                <Tag kind={m.kind} />
                {formatDuration(m.t)}
              </span>
              <span className="text-right text-muted-foreground tabular-nums">
                {[
                  m.angle !== null ? `Turn ${Math.round(m.angle)}°` : null,
                  m.speedLoss !== null ? `${Math.round(m.speedLoss)} % loss` : null,
                  m.duration !== null ? seconds(m.duration) : null,
                ]
                  .filter(Boolean)
                  .join(" · ")}
              </span>
            </li>
          ))}
        </ul>
      )}
      {maneuvers.length > MANEUVERS_COLLAPSED && (
        <Button
          variant="secondary"
          size="sm"
          className="mt-2.5 w-full"
          aria-expanded={showAll}
          aria-controls={listId}
          onClick={() => setShowAll(!showAll)}
        >
          {showAll ? "Show fewer" : `Show all ${maneuvers.length}`}
        </Button>
      )}
    </PanelSection>
  );
}

function SailingWind({ summary, units }: { summary: SportSession["summary"]; units: Units }) {
  const wind = num(summary?.windFrom);
  if (!summary || wind === null) return null;
  const resolved = summary.windResolved === true;
  const direction = Math.round(wind) % 360;
  const windText = resolved
    ? `${direction}° true`
    : `${direction}° / ${(direction + 180) % 360}° true`;
  const source = summary.windSource === "user" ? "entered" : "estimated";
  const speedStats = resolved
    ? ([
        ["VMG upwind", summary.upwindVMG],
        ["VMG downwind", summary.downwindVMG],
      ] as const)
    : ([["VMG along the wind axis", summary.axisVMG]] as const);
  const angle = num(resolved ? summary.pointing : summary.axisAngle);
  const confidence = num(summary.axisConfidence);
  const starboard = num(summary.starboardTime);
  const port = num(summary.portTime);
  return (
    <PanelSection title="Wind and VMG" data-section="sailing-wind">
      <MetricList className="grid-cols-2 gap-x-3 gap-y-3.5">
        <Fact
          label={resolved ? `True wind from (${source})` : `Wind axis (${source})`}
          value={windText}
        />
        {source === "estimated" && confidence !== null && (
          <Fact label="Axis confidence" value={`${Math.round(confidence * 100)} %`} />
        )}
        {speedStats.map(([label, field]) => {
          const value = num(field);
          return value === null ? null : (
            <MetricValue
              key={label}
              label={label}
              value={formatSpeed(value, units)}
              metric="speed"
              size="md"
            />
          );
        })}
        {angle !== null && (
          <Fact
            label={resolved ? "Pointing" : "Angle to the wind axis"}
            value={`${Math.round(angle)}°`}
          />
        )}
        {resolved && starboard !== null && (
          <MetricValue
            label="On starboard tack"
            value={formatDuration(starboard)}
            metric="time"
            size="md"
          />
        )}
        {resolved && port !== null && (
          <MetricValue label="On port tack" value={formatDuration(port)} metric="time" size="md" />
        )}
      </MetricList>
    </PanelSection>
  );
}

const BESTS: [key: string, label: string][] = [
  ["best5x10s", "5 × 10 s"],
  ["best100m", "100 m"],
  ["best500m", "500 m"],
  ["bestNauticalMile", "Nautical mile"],
  ["best1h", "1 hour"],
  ["alpha500", "Alpha 500"],
];

function SpeedBests({ session, units }: { session: SportSession; units: Units }) {
  const summary = session.summary ?? {};
  const bests = BESTS.flatMap(([key, label]) => {
    const value = num(summary[key]);
    return value === null ? [] : [{ key, label, value }];
  });
  if (bests.length === 0) return null;
  return (
    <PanelSection title="Speed bests" data-section="speed-bests">
      <MetricList className="grid-cols-2 gap-x-3 gap-y-3.5">
        {bests.map((b) => (
          <MetricValue
            key={b.key}
            label={b.label}
            value={formatSpeed(b.value, units)}
            metric="speed"
            size="md"
          />
        ))}
      </MetricList>
    </PanelSection>
  );
}

/**
 * Strokes, once the track summary carries them. Today it doesn't (docs/metrics.md: strokes
 * come from the raw recording), so the section stays hidden until it does.
 */
function Strokes({ session }: { session: SportSession }) {
  const strokes = num(session.summary?.strokes);
  if (strokes === null) return null;
  const distance = session.distanceM;
  const perStroke =
    num(session.summary?.distancePerStroke) ??
    (distance !== null && strokes > 0 ? distance / strokes : null);
  return (
    <PanelSection title="Strokes" data-section="strokes">
      <MetricList className="grid-cols-2 gap-x-3 gap-y-3.5">
        <MetricValue
          label="Strokes"
          value={Math.round(strokes).toLocaleString("en-US")}
          metric="time"
          size="md"
        />
        {perStroke !== null && (
          // Distance per stroke is in meters whatever the units (docs/metrics.md).
          <MetricValue
            label="Per stroke"
            value={`${perStroke.toFixed(2)} m`}
            metric="distance"
            size="md"
          />
        )}
      </MetricList>
    </PanelSection>
  );
}

function Laps({ session, units }: { session: SportSession; units: Units }) {
  const laps = Array.isArray(session.summary?.laps)
    ? (session.summary.laps as Record<string, unknown>[])
    : [];
  if (laps.length === 0) return null;
  return (
    <PanelSection title="Laps" count={laps.length} data-section="laps">
      <div className="-mx-1 overflow-x-auto">
        <table className="w-full border-collapse text-sm tabular-nums">
          <thead>
            <tr className="text-xs font-semibold tracking-[0.06em] text-muted-foreground uppercase">
              <th scope="col" className="px-1 py-2 text-left font-semibold">
                Lap
              </th>
              <th scope="col" className="px-1 py-2 text-right font-semibold">
                Distance
              </th>
              <th scope="col" className="px-1 py-2 text-right font-semibold">
                Moving
              </th>
              <th scope="col" className="px-1 py-2 text-right font-semibold">
                Avg
              </th>
            </tr>
          </thead>
          <tbody>
            {laps.map((lap, i) => {
              const distance = num(lap.distance);
              const moving = num(lap.movingTime);
              const speed = distance !== null && moving ? distance / moving : null;
              return (
                // biome-ignore lint/suspicious/noArrayIndexKey: laps have no ID and never reorder.
                <tr key={i} className="border-t">
                  <td className="px-1 py-2">
                    {i + 1}
                    {lap.auto === true && <span className="ml-1 text-muted-foreground">auto</span>}
                  </td>
                  <td className="px-1 py-2 text-right">{formatDistance(distance, units)}</td>
                  <td className="px-1 py-2 text-right">{formatDuration(moving)}</td>
                  <td className="px-1 py-2 text-right">{formatSpeed(speed, units)}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </PanelSection>
  );
}

/** Motorboating on the web is the distance (docs/metrics.md); the rest needs the iPhone. */
function Trip({ session, units }: { session: SportSession; units: Units }) {
  return (
    <PanelSection title="Trip" data-section="trip">
      <MetricList className="grid-cols-2">
        <MetricValue
          label="Distance"
          value={formatDistance(session.distanceM, units)}
          metric="distance"
          size="md"
        />
      </MetricList>
      <p className="mt-3 text-sm text-muted-foreground">
        The trip log, engine time and fuel estimate are in the iPhone app.
      </p>
    </PanelSection>
  );
}
