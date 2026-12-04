import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { parsePeriod, SessionStatisticsView } from "@/components/session/session-statistics";
import { useSessionsState } from "./sessions";

export const Route = createFileRoute("/sessions/statistics")({
  validateSearch: (search: Record<string, unknown>): { period?: "week" | "year" } => {
    const period = parsePeriod(search.period);
    return period === "month" ? {} : { period };
  },
  component: SessionStatistics,
});

function SessionStatistics() {
  const state = useSessionsState();
  const period = parsePeriod(Route.useSearch().period);
  const navigate = useNavigate({ from: Route.fullPath });
  if (!state) return null;
  return (
    <SessionStatisticsView
      {...state}
      period={period}
      onPeriodChange={(next) =>
        navigate({
          search: (prev) => ({ ...prev, period: next === "month" ? undefined : next }),
          replace: true,
        })
      }
    />
  );
}
