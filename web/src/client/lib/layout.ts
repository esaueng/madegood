/**
 * How a route sits in the root layout, set with `staticData: { layout }` on the route:
 * - "default": centered, at most 64 rem wide (the pages as they were before Night Water);
 * - "wide": centered at the site's 1200 px content width;
 * - "bleed": full width with no gutters, for a hero band or a full-bleed map. The page puts
 *   SITE_CONTAINER around its own text.
 */
export type PageLayout = "default" | "wide" | "bleed";

declare module "@tanstack/react-router" {
  interface StaticDataRouteOption {
    layout?: PageLayout;
  }
}

/**
 * The sticky top bar's height at every width; styles.css sets `scroll-padding-top` from it so
 * anchor targets are never hidden under the bar.
 */
export const TOP_BAR_HEIGHT = "h-[60px]";

/** The 1200 px content column with 16 px gutters on phones and 24 px from `sm` up. */
export const SITE_CONTAINER = "mx-auto w-full max-w-[75rem] px-4 sm:px-6";

/** The `<main>` classes for each layout. */
export const MAIN_LAYOUT: Record<PageLayout, string> = {
  default: "mx-auto w-full max-w-5xl px-4 pb-16 sm:px-6",
  wide: `${SITE_CONTAINER} pb-16`,
  bleed: "w-full",
};

/**
 * Top-bar link classes. Each is at least 44 × 44 px at every width (WCAG 2.5.5), also on
 * phones, where the labels hide and only an icon or the logo is left.
 */
export const LOGO_LINK =
  "flex min-h-11 min-w-11 items-center justify-center gap-2.5 rounded-lg text-[17px] font-bold sm:justify-start";

/** A pill in the main nav; its label hides on phones but stays its accessible name. */
export const NAV_LINK =
  "inline-flex min-h-11 min-w-11 items-center justify-center gap-1.5 rounded-full px-3 text-[15px] font-semibold text-muted-foreground transition-colors hover:bg-muted hover:text-foreground sm:min-h-10 sm:px-3.5";
