import { type ResolvedTheme, useResolvedTheme } from "@/lib/theme";
import { cn } from "@/lib/utils";

/**
 * App screenshots on the landing page. They come from the app's App Store screenshot UI tests
 * (scripts/app-store-screenshots), which record a made-up demo session: no real places,
 * names or devices. iPhone captures exist in light and dark; the watch has a dark UI only.
 */
export type Screenshot = {
  /** The base name in /screenshots; the files are `<name>-light.webp` and `<name>-dark.webp`. */
  name: string;
  alt: string;
  caption: string;
};

export const IPHONE_SIZE = { width: 402, height: 874 } as const;
/**
 * The watch capture is cropped below its top row: watchOS simulators can't override the clock,
 * so it would show the time the screenshots were made.
 */
export const WATCH_SIZE = { width: 211, height: 194 } as const;

export const HERO_PHONE: Screenshot = {
  name: "iphone-live",
  alt: "MadeGood on iPhone recording a sailing session: speed 4.9 knots, elapsed time, distance and course, with VMG, the estimated wind axis and the tack count.",
  caption: "Recording a sailing session",
};

export const HERO_WATCH = {
  src: "/screenshots/watch-sports.webp",
  alt: "MadeGood on Apple Watch: the start screen with a tile for each sport.",
} as const;

export const SEE_IT: Screenshot[] = [
  {
    name: "iphone-history",
    alt: "History: a totals card with distance, moving time, fastest 10 seconds and the number of sessions, above route cards grouped by month.",
    caption: "History: route cards and totals",
  },
  {
    name: "iphone-session-map",
    alt: "A sailing session: the speed-colored route on a map marked not for navigation, with the session panel and its speed chart below.",
    caption: "Map-first session detail",
  },
  {
    name: "iphone-session-stats",
    alt: "The same sailing session's numbers: distance, moving time, average and best speeds and heart rate, above a heart-rate chart.",
    caption: "Session numbers and heart rate",
  },
  {
    name: "iphone-kayak",
    alt: "A kayak session: the route on a small map, a speed chart in km/h, then distance in km, moving and total time, speeds in km/h and heart rate in bpm.",
    caption: "A kayak session",
  },
];

/**
 * A screenshot in the site's theme: the light capture, and the dark one under `dark:` (which
 * follows the theme switch, not only the system setting). Both carry the alt text: the hidden
 * one is `display: none`, so a screen reader hears only the one showing, in either theme.
 */
export function ThemedScreenshot({
  shot,
  priority = false,
  className,
}: {
  shot: Screenshot;
  /** For the hero: load the showing capture at once and first, not lazily. */
  priority?: boolean;
  className?: string;
}) {
  const theme = useResolvedTheme();
  // Only the hero's showing capture loads at once. The other theme's stays lazy: it is
  // `display: none`, so the browser skips it until the theme changes.
  const loading = (variant: ResolvedTheme) =>
    priority && variant === theme
      ? ({ loading: "eager", fetchPriority: "high" } as const)
      : ({ loading: "lazy", fetchPriority: priority ? "low" : "auto" } as const);
  return (
    <>
      <img
        src={`/screenshots/${shot.name}-light.webp`}
        alt={shot.alt}
        {...IPHONE_SIZE}
        {...loading("light")}
        decoding="async"
        className={cn("block h-auto w-full dark:hidden", className)}
      />
      <img
        src={`/screenshots/${shot.name}-dark.webp`}
        alt={shot.alt}
        {...IPHONE_SIZE}
        {...loading("dark")}
        decoding="async"
        className={cn("hidden h-auto w-full dark:block", className)}
      />
    </>
  );
}
