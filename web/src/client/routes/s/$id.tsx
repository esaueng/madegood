import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { ChevronLeft } from "lucide-react";
import { lazy, type ReactNode, Suspense, useEffect, useMemo, useState } from "react";
import { AppleWeatherMark } from "@/components/apple-weather-mark";
import { SessionDetailLayout } from "@/components/session/detail-layout";
import { MapFallback } from "@/components/session/map-chrome";
import { Fact, num, PanelSection } from "@/components/session/panel-section";
import { REPLAY_CONTROLS_HEIGHT, ReplayControls, useReplay } from "@/components/session/replay";
import { SportSection } from "@/components/session/sport-section";
import { MetricList, MetricValue } from "@/components/ui/metric-value";
import { SportBadge } from "@/components/ui/sport-badge";
import { VISIBILITY } from "@/components/visibility";
import {
  ApiError,
  apiFetch,
  fetchSession,
  type Session,
  type Units,
  updateSession,
  type Visibility,
} from "@/lib/api";
import { useMe } from "@/lib/auth";
import { CHART_BLOCK_HEIGHT, chartsFor } from "@/lib/chart-scale";
import {
  formatDate,
  formatDistance,
  formatDuration,
  formatSpeed,
  SPORT_NAMES,
  sessionTitle,
} from "@/lib/format";
import { SITE_CONTAINER } from "@/lib/layout";
import { mapPadding, useSessionLayout } from "@/lib/session-layout";
import { useSharingAvailable } from "@/lib/site-config";
import {
  fetchTrack,
  heartRateAt,
  positionAt,
  speedScaleRange,
  type Track,
  TrackTooLargeError,
  trackForViewer,
} from "@/lib/track";

// MapLibre and Recharts are large; load them only on this page, after the stats.
const TrackMap = lazy(() => import("@/components/session/track-map"));
const SessionCharts = lazy(() => import("@/components/session/charts"));

export const Route = createFileRoute("/s/$id")({
  staticData: { layout: "bleed" },
  component: SessionPage,
});

/** Fills the map's space while the track or MapLibre loads, so nothing moves when it arrives. */
const mapPlaceholder = <div className="absolute inset-0 animate-pulse bg-muted" aria-hidden />;

function SessionPage() {
  const { id } = Route.useParams();
  const { data: me } = useMe();
  const units: Units = me?.units ?? "nautical";
  const session = useQuery({
    queryKey: ["session", id],
    queryFn: () => fetchSession(id),
    retry: (count, error) => !(error instanceof ApiError && error.status < 500) && count < 2,
  });
  const sailing = session.data?.sport === "sailing";
  const track = useQuery({
    queryKey: ["session", id, "track", sailing ? session.data?.updatedAt : null],
    queryFn: () => fetchTrack(apiFetch, id),
    retry: (count, error) => !(error instanceof TrackTooLargeError) && count < 2,
    enabled: session.data?.hasTrack === true,
    staleTime: sailing ? 0 : Number.POSITIVE_INFINITY,
  });

  useEffect(() => {
    if (session.data) document.title = `${sessionTitle(session.data)} · MadeGood`;
    else if (session.isError) document.title = "MadeGood";
  }, [session.data, session.isError]);

  if (session.isPending) {
    return (
      <SessionDetailLayout map={mapPlaceholder}>
        <PanelSkeleton />
      </SessionDetailLayout>
    );
  }
  if (session.isError) {
    const missing = session.error instanceof ApiError && session.error.status === 404;
    return (
      <section className={`${SITE_CONTAINER} py-24 text-center`}>
        <h1 className="text-2xl font-semibold">
          {missing ? "Session not found" : "Could not load this session"}
        </h1>
        <p className="mt-2 text-muted-foreground">
          {missing
            ? "It may be private, deleted, or the link may be wrong."
            : "Try again in a moment."}
        </p>
        {missing && !me && (
          <p className="mt-4 text-sm">
            <Link to="/signin" search={{ next: `/s/${id}` }} className="underline">
              Sign in
            </Link>{" "}
            if it is yours.
          </p>
        )}
      </section>
    );
  }

  const s = session.data;
  if (s.hasTrack && track.data) {
    return (
      <TrackedSession
        key={s.id}
        session={s}
        source={track.data}
        units={units}
        showProfile={!session.isFetching}
      />
    );
  }
  const notice = !s.hasTrack
    ? "No track has been uploaded for this session yet."
    : track.isPending
      ? null
      : track.error instanceof TrackTooLargeError
        ? "This track is too long to show to anyone but its owner."
        : track.isError
          ? "The track could not be loaded."
          : "The track is not available.";
  return (
    <SessionDetailLayout map={notice === null ? mapPlaceholder : null}>
      <PanelHeader session={s} units={units} showProfile={!session.isFetching} />
      {notice === null ? (
        <ReplayPlaceholder heartRate={s.isOwner && num(s.summary?.heartRateAverage) !== null} />
      ) : (
        <PanelSection title="Track">
          <p className="text-[15px] text-muted-foreground">{notice}</p>
        </PanelSection>
      )}
      <PanelFooter session={s} track={null} units={units} />
    </SessionDetailLayout>
  );
}

/** The page once the track is in: map, replay, charts and the sport section. */
function TrackedSession({
  session,
  source,
  units,
  showProfile,
}: {
  session: Session;
  source: Track;
  units: Units;
  showProfile: boolean;
}) {
  // Heart rate is the owner's alone; memoized so the map and charts keep their caches.
  const track = useMemo(() => trackForViewer(source, session.isOwner), [source, session.isOwner]);
  const replay = useReplay(track.endT);
  const speedRange = useMemo(() => speedScaleRange(track.fixes), [track]);
  const cursor = useMemo(() => positionAt(track, replay.cursorT), [track, replay.cursorT]);
  const hr = heartRateAt(track.hr, replay.cursorT);
  const layout = useSessionLayout();
  const padding = useMemo(() => mapPadding(layout), [layout]);
  const [mapUnavailable, setMapUnavailable] = useState(false);
  const hasMap = track.fixes.length > 0 && !mapUnavailable;
  const empty = track.fixes.length === 0 && track.hr.length === 0;

  return (
    <SessionDetailLayout
      map={
        hasMap ? (
          <Suspense fallback={mapPlaceholder}>
            <TrackMap
              track={track}
              speedRange={speedRange}
              cursor={cursor}
              isOwner={session.isOwner}
              units={units}
              padding={padding}
              onUnavailable={() => setMapUnavailable(true)}
            />
          </Suspense>
        ) : null
      }
    >
      <PanelHeader session={session} units={units} showProfile={showProfile} />
      {mapUnavailable && (
        <PanelSection title="Map">
          <MapFallback />
        </PanelSection>
      )}
      {empty ? (
        <PanelSection title="Track">
          <p className="text-[15px] text-muted-foreground">This track has no positions to show.</p>
        </PanelSection>
      ) : (
        <PanelSection title="Replay" data-section="replay">
          <ReplayControls
            cursorT={replay.cursorT}
            endT={track.endT}
            playing={replay.playing}
            rate={replay.rate}
            onToggle={replay.toggle}
            onSeek={replay.seek}
            onRate={replay.setRate}
            speed={
              track.fixes.length > 0
                ? cursor?.spd != null
                  ? formatSpeed(cursor.spd, units)
                  : "–"
                : null
            }
            heartRate={hr === null ? null : `${Math.round(hr)} bpm`}
          />
          <div className="mt-4">
            <Suspense fallback={<ChartPlaceholders count={chartCount(track)} />}>
              <SessionCharts
                track={track}
                units={units}
                cursorT={replay.cursorT}
                cursorSpeed={cursor?.spd ?? null}
                cursorHeartRate={hr}
                onSeek={replay.seek}
              />
            </Suspense>
          </div>
        </PanelSection>
      )}
      <PanelFooter session={session} track={track} units={units} />
    </SessionDetailLayout>
  );
}

/** How many charts the track draws (lib/chart-scale's chartsFor), for their placeholders. */
const chartCount = (track: Track) => {
  const shown = chartsFor(track);
  return Number(shown.speed) + Number(shown.heartRate);
};

function ChartPlaceholders({ count }: { count: number }) {
  return (
    <div className="grid gap-4" aria-hidden>
      {Array.from({ length: count }, (_, i) => (
        <div
          // biome-ignore lint/suspicious/noArrayIndexKey: placeholders are interchangeable.
          key={i}
          className="animate-pulse rounded-[14px] bg-muted"
          style={{ height: CHART_BLOCK_HEIGHT }}
        />
      ))}
    </div>
  );
}

/** Replay and charts while the track downloads, at their final heights. */
function ReplayPlaceholder({ heartRate }: { heartRate: boolean }) {
  return (
    <PanelSection title="Replay" aria-busy="true">
      <div
        className="animate-pulse rounded-[14px] bg-muted"
        style={{ height: REPLAY_CONTROLS_HEIGHT }}
        aria-hidden
      />
      <div className="mt-4">
        <ChartPlaceholders count={heartRate ? 2 : 1} />
      </div>
    </PanelSection>
  );
}

/** The panel while the session loads: the header's shape, so the real one doesn't jump. */
function PanelSkeleton() {
  return (
    <section className="px-4 py-[18px] min-[900px]:px-[22px] min-[900px]:py-5" aria-busy="true">
      <p className="sr-only" role="status">
        Loading…
      </p>
      <div aria-hidden className="animate-pulse">
        <div className="h-11 w-24 rounded-lg bg-muted" />
        <div className="mt-2 flex items-center gap-3">
          <div className="size-10 rounded-full bg-muted" />
          <div className="grid flex-1 gap-2">
            <div className="h-6 w-2/3 rounded-md bg-muted" />
            <div className="h-4 w-1/2 rounded-md bg-muted" />
          </div>
        </div>
        <div className="mt-5 grid grid-cols-2 gap-x-3 gap-y-4">
          {[0, 1, 2, 3].map((i) => (
            <div key={i} className="h-[58px] rounded-lg bg-muted" />
          ))}
        </div>
      </div>
    </section>
  );
}

function PanelHeader({
  session,
  units,
  showProfile,
}: {
  session: Session;
  units: Units;
  showProfile: boolean;
}) {
  const { data: me } = useMe();
  const owner = showProfile && session.visibility === "public" ? session.owner : null;
  return (
    <section className="px-4 pt-2 pb-[18px] min-[900px]:px-[22px] min-[900px]:pt-5 min-[900px]:pb-5">
      {me && (
        <Link
          to="/sessions"
          className="-ml-1 inline-flex min-h-11 items-center gap-1 rounded-lg pr-2 text-[15px] font-semibold text-accent-foreground hover:underline sm:min-h-9"
        >
          <ChevronLeft className="size-[18px]" aria-hidden />
          Sessions
        </Link>
      )}
      <div className="mt-2 flex items-center gap-3">
        <SportBadge sport={session.sport} size="md" />
        <div className="min-w-0">
          <h1 className="text-[24px] leading-tight font-extrabold tracking-[-0.01em] wrap-anywhere">
            {sessionTitle(session)}
          </h1>
          <p className="text-sm text-muted-foreground wrap-anywhere">
            {SPORT_NAMES[session.sport]} · {formatDate(session.startedAt)}
            {owner && (
              <>
                {owner.displayName ? " · by " : " · "}
                <Link
                  to="/u/$profileKey"
                  params={{ profileKey: owner.profileKey }}
                  className="text-accent-foreground underline underline-offset-4"
                >
                  {owner.displayName ?? "Public profile"}
                </Link>
              </>
            )}
          </p>
        </div>
      </div>
      <VisibilityControl session={session} />
      <Metrics session={session} units={units} />
    </section>
  );
}

/** The visibility control, only while sharing is available on this server. */
function VisibilityControl({ session }: { session: Session }) {
  const queryClient = useQueryClient();
  const sharing = useSharingAvailable();
  const sharingOff = useMe().data?.sharingEnabled === false;
  const change = useMutation({
    mutationFn: (visibility: Visibility) => updateSession(session.id, { visibility }),
    onSuccess: (updated) => {
      const key = ["session", session.id];
      // PATCH updates visibility. The detail view refreshes the wind for shared sessions.
      queryClient.setQueryData<Session>(key, (previous) => ({
        ...updated,
        wind: updated.visibility === "private" ? null : (previous?.wind ?? null),
      }));
      queryClient.invalidateQueries({ queryKey: key, exact: true });
      queryClient.invalidateQueries({ queryKey: ["sessions"] });
      queryClient.invalidateQueries({ queryKey: ["profile"] });
    },
  });
  if (!sharing) return null;
  const current = VISIBILITY[session.visibility];
  if (!session.isOwner) {
    return (
      <span className="mt-3 inline-flex items-center gap-1.5 rounded-full border px-3 py-1 text-sm text-muted-foreground">
        <current.icon className="size-3.5" aria-hidden />
        {current.label}
      </span>
    );
  }
  return (
    <label className="mt-3 flex flex-wrap items-center gap-2 text-sm">
      <span className="text-muted-foreground">Visibility</span>
      <select
        className="h-11 rounded-[10px] border bg-card px-2 sm:h-9"
        value={session.visibility}
        disabled={change.isPending}
        onChange={(event) => change.mutate(event.target.value as Visibility)}
        title={current.hint}
      >
        {(Object.keys(VISIBILITY) as Visibility[]).map((v) => (
          <option key={v} value={v} disabled={sharingOff && v !== "private"}>
            {VISIBILITY[v].label}
          </option>
        ))}
      </select>
      {sharingOff && (
        <Link to="/settings" className="text-muted-foreground underline underline-offset-4">
          Sharing is off
        </Link>
      )}
      {change.isError && <span className="text-destructive">Not saved</span>}
    </label>
  );
}

/** Two by two primary metrics, then the rest under a dashed rule, as in the app. */
function Metrics({ session, units }: { session: Session; units: Units }) {
  const summary = session.summary ?? {};
  const max2 = num(summary.maxSpeed2s) ?? session.maxSpeedMps;
  const max10 = num(summary.maxSpeed10s);
  const hrAvg = num(summary.heartRateAverage);
  const hrMax = num(summary.heartRateMax);
  const secondary: ReactNode[] = [
    <MetricValue
      key="total"
      label="Total time"
      value={formatDuration(session.durationS)}
      metric="time"
      size="md"
    />,
  ];
  if (max10 !== null) {
    secondary.push(
      <MetricValue
        key="max2"
        label="Max 2 s"
        value={formatSpeed(max2, units)}
        metric="speed"
        size="md"
      />,
    );
  }
  if (hrAvg !== null) {
    secondary.push(
      <MetricValue
        key="hr-avg"
        label="Avg heart rate"
        value={`${Math.round(hrAvg)} bpm`}
        metric="heart"
        size="md"
      />,
    );
  }
  if (hrMax !== null) {
    secondary.push(
      <MetricValue
        key="hr-max"
        label="Max heart rate"
        value={`${Math.round(hrMax)} bpm`}
        metric="heart"
        size="md"
      />,
    );
  }
  return (
    <>
      <MetricList className="mt-5 grid-cols-2 gap-x-3 gap-y-4" data-metrics="primary">
        <MetricValue
          label="Distance"
          value={formatDistance(session.distanceM, units)}
          metric="distance"
          size="lg"
        />
        <MetricValue
          label="Moving time"
          value={formatDuration(session.movingS)}
          metric="time"
          size="lg"
        />
        {/* Without a 10 s best (older tracks), the 2 s best takes its place. */}
        <MetricValue
          label={max10 !== null ? "Max 10 s" : "Max 2 s"}
          value={formatSpeed(max10 ?? max2, units)}
          metric="speed"
          size="lg"
        />
        <MetricValue
          label="Average"
          value={formatSpeed(session.avgSpeedMps, units)}
          metric="speed"
          size="lg"
        />
      </MetricList>
      <MetricList
        className="mt-[18px] grid-cols-2 gap-x-3 gap-y-3.5 border-t border-dashed pt-4"
        data-metrics="secondary"
      >
        {secondary}
      </MetricList>
    </>
  );
}

/** Everything after replay: the sport section, the modelled wind, notes and the disclaimer. */
function PanelFooter({
  session,
  track,
  units,
}: {
  session: Session;
  track: Track | null;
  units: Units;
}) {
  return (
    <>
      <SportSection session={session} track={track} units={units} />
      {session.wind?.source === "weatherkit" && <SessionWind wind={session.wind} units={units} />}
      {session.notes && (
        <PanelSection title="Notes">
          <p className="text-[15px] whitespace-pre-wrap wrap-anywhere">{session.notes}</p>
        </PanelSection>
      )}
      <p className="border-t px-4 py-4 text-[13px] text-muted-foreground min-[900px]:px-[22px]">
        Routes and charts are not for navigation.
      </p>
    </>
  );
}

function SessionWind({ wind, units }: { wind: NonNullable<Session["wind"]>; units: Units }) {
  const direction =
    wind.directionDeg === null ? "–" : `${Math.round(wind.directionDeg) % 360}° true`;
  return (
    <PanelSection title="Modelled wind">
      <MetricList className="grid-cols-2 gap-x-3 gap-y-3.5">
        <Fact label="From" value={direction} />
        <MetricValue
          label="Avg wind speed"
          value={formatSpeed(wind.speedMps, units)}
          metric="speed"
          size="md"
        />
        {wind.gustMps !== null && (
          <MetricValue
            label="Peak gust"
            value={formatSpeed(wind.gustMps, units)}
            metric="speed"
            size="md"
          />
        )}
      </MetricList>
      <div className="mt-3 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-muted-foreground">
        <AppleWeatherMark />
        <span>Not for navigation.</span>
      </div>
    </PanelSection>
  );
}
