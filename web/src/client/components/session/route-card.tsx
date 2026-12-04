import { Link } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { MetricList, MetricValue } from "@/components/ui/metric-value";
import { SportBadge } from "@/components/ui/sport-badge";
import type { Units } from "@/lib/domain";
import {
  type DateFormatOptions,
  formatDistance,
  formatDurationWords,
  formatSpeed,
  sessionHeading,
} from "@/lib/format";
import { type ListSession, maxSpeed10s } from "@/lib/session-stats";
import { cn } from "@/lib/utils";
import { SafeRouteThumb } from "./route-thumb";

/**
 * A session in the list, as the app's route card: the speed-colored map, the sport badge,
 * title and date, then Distance, Moving, Average and Max 10 s. The whole card is one link
 * (the title's, stretched over the card), and the card draws the focus ring.
 */
export function RouteCard({
  session,
  units,
  badge,
  dateFormat,
}: {
  session: ListSession;
  units: Units;
  /**
   * Shown after the title: the visibility icon once sharing is available. While sharing is
   * off every session is private, so the route passes nothing.
   */
  badge?: ReactNode;
  dateFormat?: DateFormatOptions;
}) {
  const { title, subtitle } = sessionHeading(session, dateFormat);
  return (
    <article
      className={cn(
        "group relative flex flex-col overflow-hidden rounded-card border bg-card shadow-card transition-colors",
        "hover:border-primary/60",
        // The link's own outline would ring only the title; the card shows it instead.
        "has-[a:focus-visible]:outline-2 has-[a:focus-visible]:outline-offset-2 has-[a:focus-visible]:outline-ring has-[a:focus-visible]:outline-solid",
      )}
    >
      <SafeRouteThumb session={session} className="border-b" />
      <div className="flex flex-col gap-3.5 p-4 pt-3.5">
        <div className="flex min-w-0 items-center gap-3">
          <SportBadge sport={session.sport} />
          <div className="min-w-0">
            <h3 className="flex items-center gap-1.5 text-[17px] font-semibold leading-snug">
              <Link
                to="/s/$id"
                params={{ id: session.id }}
                className="truncate outline-none after:absolute after:inset-0 after:z-[3] after:content-['']"
              >
                {title}
              </Link>
              {badge}
            </h3>
            <p className="truncate text-sm text-muted-foreground">{subtitle}</p>
          </div>
        </div>
        <MetricList className="grid-cols-2 gap-x-3 gap-y-2.5 min-[420px]:grid-cols-4">
          <MetricValue
            label="Distance"
            metric="distance"
            size="card"
            value={formatDistance(session.distanceM, units)}
          />
          <MetricValue
            label="Moving"
            metric="time"
            size="card"
            value={formatDurationWords(session.movingS)}
          />
          <MetricValue
            label="Average"
            metric="speed"
            size="card"
            value={formatSpeed(session.avgSpeedMps, units)}
          />
          <MetricValue
            label="Max 10 s"
            metric="speed"
            size="card"
            value={formatSpeed(maxSpeed10s(session), units)}
          />
        </MetricList>
      </div>
    </article>
  );
}
