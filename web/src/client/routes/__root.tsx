import type { QueryClient } from "@tanstack/react-query";
import {
  createRootRouteWithContext,
  Link,
  Outlet,
  rootRouteId,
  useNavigate,
  useRouterState,
} from "@tanstack/react-router";
import { useEffect } from "react";
import { Button, buttonVariants } from "@/components/ui/button";
import { signInUrl } from "@/lib/api";
import { useMe, useSignOut } from "@/lib/auth";
import { pageMeta } from "@/lib/page-meta";

export const Route = createRootRouteWithContext<{ queryClient: QueryClient }>()({
  component: RootLayout,
  notFoundComponent: NotFound,
});

function Account() {
  const { data: me, isPending } = useMe();
  const signOut = useSignOut();
  const navigate = useNavigate();
  const location = useRouterState({ select: (s) => s.location.href });
  if (isPending) return null;
  if (!me) {
    return (
      <a
        href={signInUrl(
          location === "/" || location.startsWith("/signin") ? "/sessions" : location,
        )}
        className={buttonVariants({ size: "sm", variant: "outline" })}
      >
        Sign in
      </a>
    );
  }
  return (
    <nav aria-label="Account" className="flex items-center gap-1 sm:gap-2">
      <Link
        to="/sessions"
        className="rounded-md px-2 py-2 text-sm hover:bg-accent"
        activeProps={{ className: "font-semibold" }}
        activeOptions={{ exact: true }}
      >
        Sessions
      </Link>
      <Link
        to="/settings"
        className="rounded-md px-2 py-2 text-sm hover:bg-accent"
        activeProps={{ className: "font-semibold" }}
      >
        Settings
      </Link>
      <Button
        size="sm"
        variant="ghost"
        onClick={async () => {
          await signOut();
          await navigate({ to: "/" });
        }}
      >
        Sign out
      </Button>
    </nav>
  );
}

const GITHUB_URL = "https://github.com/esaueng/madegood";
const footerLink = "underline underline-offset-2";

function RootLayout() {
  const pathname = useRouterState({ select: (s) => s.location.pathname });
  // A path no route matches leaves only the root match (and shows NotFound).
  const notFound = useRouterState({
    select: (s) => s.matches[s.matches.length - 1]?.routeId === rootRouteId,
  });
  // The Worker puts a session's or profile's title into /s/:id and /u/:profileKey (Open Graph);
  // those pages keep it current, and every other page sets its own or the site's.
  useEffect(() => {
    const page = pageMeta(pathname, notFound);
    if (!page) return;
    document.title = page.title;
    document.querySelector('meta[name="description"]')?.setAttribute("content", page.description);
  }, [pathname, notFound]);
  return (
    <div className="flex min-h-dvh flex-col bg-background text-foreground">
      <a
        href="#main"
        className="sr-only rounded-md bg-background px-3 py-2 text-sm focus:not-sr-only focus:absolute focus:top-2 focus:left-2 focus:z-50"
      >
        Skip to content
      </a>
      <header className="mx-auto flex w-full max-w-5xl items-center justify-between gap-3 px-4 py-4">
        <Link to="/" className="flex items-center gap-2 font-semibold">
          <img src="/favicon.svg" alt="" className="size-7 rounded-md" />
          {/* The account links need the room on phones; the logo keeps its accessible name. */}
          <span className="max-[400px]:sr-only">MadeGood</span>
        </Link>
        <Account />
      </header>
      <main id="main" tabIndex={-1} className="mx-auto w-full max-w-5xl flex-1 px-4 pb-16">
        <Outlet />
      </main>
      <Footer />
    </div>
  );
}

function Footer() {
  return (
    <footer className="mx-auto w-full max-w-5xl px-4">
      <p className="border-t py-6 text-xs text-muted-foreground">
        Open source under the{" "}
        <a href={`${GITHUB_URL}/blob/main/LICENSE`} className={footerLink}>
          Apache License 2.0
        </a>
        .{" "}
        <a href={GITHUB_URL} className={footerLink}>
          GitHub
        </a>
        .{" "}
        <Link to="/privacy" className={footerLink}>
          Privacy
        </Link>
        .{" "}
        <Link to="/support" className={footerLink}>
          Support
        </Link>
      </p>
    </footer>
  );
}

function NotFound() {
  return (
    <section className="py-24 text-center">
      <h1 className="text-2xl font-semibold">Page not found</h1>
      <p className="mt-2 text-muted-foreground">
        <Link to="/" className="underline">
          Back to the start
        </Link>
      </p>
    </section>
  );
}
