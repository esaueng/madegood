import type { QueryClient } from "@tanstack/react-query";
import {
  createRootRouteWithContext,
  Link,
  Outlet,
  useNavigate,
  useRouterState,
} from "@tanstack/react-router";
import { History, LifeBuoy, LogOut, Settings } from "lucide-react";
import type * as React from "react";
import { useEffect } from "react";
import { Button, buttonVariants } from "@/components/ui/button";
import { ThemeSwitch } from "@/components/ui/theme-switch";
import { signInUrl } from "@/lib/api";
import { useMe, useSignOut } from "@/lib/auth";
import { MAIN_LAYOUT, SITE_CONTAINER, TOP_BAR_HEIGHT } from "@/lib/layout";
import { isNotFound, pageMeta } from "@/lib/page-meta";
import { cn } from "@/lib/utils";

export const Route = createRootRouteWithContext<{ queryClient: QueryClient }>()({
  component: RootLayout,
  notFoundComponent: NotFound,
});

const GITHUB_URL = "https://github.com/esaueng/madegood";

/** A pill in the main nav; its label hides on phones but stays its accessible name. */
const navLink =
  "inline-flex min-h-11 items-center gap-1.5 rounded-full px-3 text-[15px] font-semibold text-muted-foreground transition-colors hover:bg-muted hover:text-foreground sm:min-h-10 sm:px-3.5";
const navLinkActive = "bg-accent text-foreground hover:bg-accent";

function NavLabel({ children }: { children: React.ReactNode }) {
  return <span className="max-sm:sr-only">{children}</span>;
}

function MainNav() {
  const { data: me } = useMe();
  return (
    <nav aria-label="Main" className="flex items-center gap-0.5 sm:ml-3">
      {me ? (
        <>
          <Link to="/sessions" className={navLink} activeProps={{ className: navLinkActive }}>
            <History className="size-[18px]" aria-hidden />
            <NavLabel>Sessions</NavLabel>
          </Link>
          <Link to="/settings" className={navLink} activeProps={{ className: navLinkActive }}>
            <Settings className="size-[18px]" aria-hidden />
            <NavLabel>Settings</NavLabel>
          </Link>
        </>
      ) : (
        <Link to="/support" className={navLink} activeProps={{ className: navLinkActive }}>
          <LifeBuoy className="size-[18px] sm:hidden" aria-hidden />
          <NavLabel>Support</NavLabel>
        </Link>
      )}
    </nav>
  );
}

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
        className={buttonVariants({ size: "sm", variant: "secondary" })}
      >
        Sign in
      </a>
    );
  }
  return (
    <Button
      size="sm"
      variant="ghost"
      className="max-sm:size-11 max-sm:px-0"
      title="Sign out"
      onClick={async () => {
        await signOut();
        await navigate({ to: "/" });
      }}
    >
      <LogOut className="size-[18px]" aria-hidden />
      <span className="max-sm:sr-only">Sign out</span>
    </Button>
  );
}

function TopBar() {
  return (
    <header className="sticky top-0 z-40 border-b bg-glass backdrop-blur-lg backdrop-saturate-150">
      <div className={cn(SITE_CONTAINER, TOP_BAR_HEIGHT, "flex items-center gap-1.5 sm:gap-3")}>
        <Link
          to="/"
          className="flex min-h-11 items-center gap-2.5 rounded-lg text-[17px] font-bold"
        >
          <img src="/favicon.svg" alt="" className="size-8 rounded-[9px]" />
          {/* The nav needs the room on phones; the logo keeps its accessible name. */}
          <span className="max-sm:sr-only">MadeGood</span>
        </Link>
        <MainNav />
        <div className="ml-auto flex items-center gap-1.5 sm:gap-2.5">
          {/* Three 44 px targets don't fit beside the nav on phones; the footer has the switch. */}
          <ThemeSwitch className="max-sm:hidden" />
          <Account />
        </div>
      </div>
    </header>
  );
}

function RootLayout() {
  const pathname = useRouterState({ select: (s) => s.location.pathname });
  const notFound = useRouterState({
    select: (s) => isNotFound(s.location.pathname, s.matches[s.matches.length - 1]?.pathname),
  });
  const layout = useRouterState({
    select: (s) => s.matches.findLast((m) => m.staticData?.layout)?.staticData.layout,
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
        className="sr-only rounded-[10px] bg-card px-3.5 py-2.5 text-sm font-semibold shadow-card focus:not-sr-only focus:fixed focus:top-2 focus:left-4 focus:z-50"
      >
        Skip to content
      </a>
      <TopBar />
      <main
        id="main"
        tabIndex={-1}
        className={cn("flex-1", MAIN_LAYOUT[notFound ? "default" : (layout ?? "default")])}
      >
        <Outlet />
      </main>
      <Footer />
    </div>
  );
}

const footerLink = "underline decoration-border underline-offset-[3px] hover:decoration-current";

function Footer() {
  return (
    <footer className="mt-auto border-t py-10 text-sm text-muted-foreground sm:pb-12">
      <div className={cn(SITE_CONTAINER, "grid gap-8 sm:grid-cols-2 lg:grid-cols-[2fr_1fr_1fr]")}>
        <div className="grid content-start gap-2.5 sm:col-span-2 lg:col-span-1">
          <p className="flex items-center gap-2.5 font-bold text-foreground">
            <img src="/favicon.svg" alt="" className="size-6 rounded-md" /> MadeGood
          </p>
          <p className="max-w-prose">
            Open-source tracking for time on the water. MadeGood is not for navigation. Its maps,
            routes and numbers are personal records, not certified measurements or nautical charts.
          </p>
        </div>
        <FooterLinks title="MadeGood">
          <li>
            <Link to="/sessions" className={footerLink}>
              Your sessions
            </Link>
          </li>
          <li>
            <Link to="/support" className={footerLink}>
              Support
            </Link>
          </li>
          <li>
            <Link to="/privacy" className={footerLink}>
              Privacy policy
            </Link>
          </li>
        </FooterLinks>
        <FooterLinks title="Open source">
          <li>
            <a href={GITHUB_URL} className={footerLink}>
              GitHub
            </a>
          </li>
          <li>
            <a href={`${GITHUB_URL}/blob/main/LICENSE`} className={footerLink}>
              Apache License 2.0
            </a>
          </li>
          <li>
            <a href={`${GITHUB_URL}/blob/main/docs/self-hosting.md`} className={footerLink}>
              Run your own server
            </a>
          </li>
        </FooterLinks>
        <div className="grid gap-2.5 sm:hidden">
          <h2 className="text-[13px] font-semibold text-foreground">Appearance</h2>
          <ThemeSwitch variant="labelled" className="w-full" />
        </div>
      </div>
    </footer>
  );
}

function FooterLinks({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <div>
      <h2 className="mb-2.5 text-[13px] font-semibold text-foreground">{title}</h2>
      <ul className="grid gap-2">{children}</ul>
    </div>
  );
}

function NotFound() {
  return (
    <section className="py-24 text-center">
      <h1 className="text-[30px] font-extrabold tracking-tight sm:text-[34px]">Page not found</h1>
      <p className="mt-2 text-muted-foreground">
        <Link to="/" className="font-semibold text-accent-foreground underline underline-offset-4">
          Back to the start
        </Link>
      </p>
    </section>
  );
}
