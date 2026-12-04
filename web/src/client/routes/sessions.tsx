import { useInfiniteQuery, useQuery } from "@tanstack/react-query";
import { createFileRoute, Outlet, useRouterState, useSearch } from "@tanstack/react-router";
import { AppleSignInButton } from "@/components/apple-sign-in-button";
import type { SessionsState } from "@/components/session/session-history";
import { SessionsHead, useSessionFilters } from "@/components/session/sessions-head";
import { VISIBILITY } from "@/components/visibility";
import type { Session } from "@/lib/api";
import { useMe } from "@/lib/auth";
import { sessionsQuery, statsQuery } from "@/lib/session-queries";
import { sessionsReturnPath, validateSessionsSearch } from "@/lib/session-stats";
import { useSharingAvailable } from "@/lib/site-config";

export const Route = createFileRoute("/sessions")({
  validateSearch: validateSessionsSearch,
  staticData: { layout: "wide" },
  component: SessionsLayout,
});

/**
 * Sessions and Statistics (/sessions/statistics): the sign-in gate and the page head, with
 * the History or Statistics view below.
 */
function SessionsLayout() {
  const { data: me, isPending } = useMe();
  const statistics = useRouterState({
    select: (s) => /\/statistics\/?$/i.test(s.location.pathname),
  });
  const search = useSearch({ strict: false }) as Record<string, unknown>;
  if (isPending) return <p className="py-16 text-muted-foreground">Loading…</p>;
  if (!me) {
    return (
      <section className="mx-auto max-w-sm py-16 text-center">
        <h1 className="text-2xl font-semibold">Your sessions</h1>
        <p className="mt-2 text-muted-foreground">Sign in to see the sessions you synced.</p>
        <AppleSignInButton next={sessionsReturnPath(statistics, search)} className="mt-6" />
      </section>
    );
  }
  return (
    <div className="pt-8 sm:pt-10">
      <SessionsHead statistics={statistics} />
      <Outlet />
    </div>
  );
}

function VisibilityIcon({ session }: { session: Pick<Session, "visibility"> }) {
  const { icon: Icon, label } = VISIBILITY[session.visibility];
  return <Icon className="size-3.5 shrink-0 text-muted-foreground" aria-label={label} />;
}

/**
 * The data both views share: the user's units, GET /me/stats, the loaded session pages and
 * the filters from the address. Null while signed out (the layout shows sign-in).
 */
export function useSessionsState(): SessionsState | null {
  const { data: me } = useMe();
  const stats = useQuery(statsQuery);
  const query = useInfiniteQuery(sessionsQuery);
  const filters = useSessionFilters();
  const sharing = useSharingAvailable();
  if (!me) return null;
  return {
    units: me.units,
    stats: stats.data,
    sessions: query.data?.pages.flatMap((page) => page.sessions),
    filters,
    error: query.isError,
    retrying: query.isRefetching,
    onRetry: () => void query.refetch(),
    hasMore: query.hasNextPage,
    loadingMore: query.isFetchingNextPage,
    onLoadMore: () => void query.fetchNextPage(),
    // Every session is private while sharing is unavailable, so the icon would say nothing.
    badge: sharing ? (session) => <VisibilityIcon session={session} /> : undefined,
  };
}
