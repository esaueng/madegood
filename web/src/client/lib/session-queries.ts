import { infiniteQueryOptions, queryOptions } from "@tanstack/react-query";
import { fetchSessions, fetchStats } from "./api";

/** The signed-in user's sessions, newest first, 20 a page (shared by History and Statistics). */
export const sessionsQuery = infiniteQueryOptions({
  queryKey: ["sessions"],
  queryFn: ({ pageParam }) => fetchSessions(pageParam),
  initialPageParam: null as string | null,
  getNextPageParam: (last) => last.nextCursor,
});

/** GET /me/stats: totals over every session, and per sport. */
export const statsQuery = queryOptions({ queryKey: ["me", "stats"], queryFn: fetchStats });
