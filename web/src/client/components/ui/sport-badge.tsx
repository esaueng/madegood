import type { ReactNode } from "react";
import type { Sport } from "@/lib/domain";
import { SPORT_NAMES } from "@/lib/format";
import { cn } from "@/lib/utils";

/**
 * The app's SportBadge: the sport's glyph in a filled accent circle. Decorative by default,
 * since a title or subtitle beside it names the sport; pass `labelled` when it stands alone.
 */
export function SportBadge({
  sport,
  size = "md",
  labelled = false,
  className,
}: {
  sport: Sport;
  /** sm 32 px (lists), md 40 px (route cards), lg 48 px (page headers). */
  size?: "sm" | "md" | "lg";
  labelled?: boolean;
  className?: string;
}) {
  const { box, glyph } = SIZES[size];
  return (
    <span
      className={cn(
        "grid flex-none place-items-center rounded-full bg-primary text-primary-foreground",
        box,
        className,
      )}
      {...(labelled ? { role: "img", "aria-label": SPORT_NAMES[sport] } : { "aria-hidden": true })}
      data-sport={sport}
    >
      <SportGlyph sport={sport} size={glyph} />
    </span>
  );
}

const SIZES = {
  sm: { box: "size-8", glyph: 16 },
  md: { box: "size-10", glyph: 20 },
  lg: { box: "size-12", glyph: 24 },
} as const;

/** The bare glyph on a 24 px grid, in currentColor (also for filters and sport tables). */
export function SportGlyph({ sport, size = 20 }: { sport: Sport; size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      {GLYPHS[sport]}
    </svg>
  );
}

const GLYPHS: Record<Sport, ReactNode> = {
  sailing: (
    <>
      <path d="M11 3v13H4.5z" fill="currentColor" />
      <path d="M12.5 5.5c3.5 3 4.8 6.6 4.5 10.5h-4.5z" fill="currentColor" />
      <path d="M3 18h18l-2.2 3H5.2z" fill="currentColor" />
    </>
  ),
  windsurfing: (
    <>
      <path d="M12 2c4 4 5.5 9 4 15H9.5z" fill="currentColor" />
      <path d="M3 19.5c3 1.2 15 1.2 18 0l-1 2H4z" fill="currentColor" />
    </>
  ),
  kayak: (
    <>
      <path d="M2 15c5 2.2 15 2.2 20 0-5-1.6-15-1.6-20 0z" fill="currentColor" />
      <path d="M5 5l14 14" stroke="currentColor" strokeWidth="2" strokeLinecap="round" />
      <path d="M3.5 3.5l3 1-2 2zM20.5 20.5l-3-1 2-2z" fill="currentColor" />
    </>
  ),
  canoe: (
    <>
      <path d="M2 14c2 4 18 4 20 0z" fill="currentColor" />
      <path d="M15 3l-3 13" stroke="currentColor" strokeWidth="2" strokeLinecap="round" />
      <path d="M11 16.5l1.7.4-1 3.2-1.8-.5z" fill="currentColor" />
    </>
  ),
  sup: (
    <>
      <path d="M3 19c4 1.4 14 1.4 18 0-4-1.2-14-1.2-18 0z" fill="currentColor" />
      <circle cx="11" cy="5" r="2" fill="currentColor" />
      <path
        d="M11 8v8M8 11l3-2 3 2M16 3v14"
        stroke="currentColor"
        strokeWidth="2"
        strokeLinecap="round"
        fill="none"
      />
    </>
  ),
  motorboating: (
    <>
      <path d="M2 15h20l-3 5H5z" fill="currentColor" />
      <path d="M7 15V10h6l3 5z" fill="currentColor" />
    </>
  ),
};
