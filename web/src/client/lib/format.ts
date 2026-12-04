import type { Sport, Units } from "./domain";

// Values arrive in SI (m, s, m/s); convert only for display (AGENTS.md). The exact
// definitions match WaterKit: 1 nm = 1852 m, 1 mi = 1609.344 m.

const SPEED: Record<Units, { factor: number; unit: string }> = {
  nautical: { factor: 3600 / 1852, unit: "kn" },
  metric: { factor: 3.6, unit: "km/h" },
  imperial: { factor: 3600 / 1609.344, unit: "mph" },
};

const DISTANCE: Record<Units, { factor: number; unit: string }> = {
  nautical: { factor: 1 / 1852, unit: "nm" },
  metric: { factor: 1 / 1000, unit: "km" },
  imperial: { factor: 1 / 1609.344, unit: "mi" },
};

export const speedUnit = (units: Units) => SPEED[units].unit;
export const toSpeed = (mps: number, units: Units) => mps * SPEED[units].factor;

export function formatSpeed(mps: number | null | undefined, units: Units): string {
  if (mps == null || !Number.isFinite(mps)) return "–";
  return `${toSpeed(mps, units).toFixed(1)} ${speedUnit(units)}`;
}

export function formatDistance(m: number | null | undefined, units: Units): string {
  if (m == null || !Number.isFinite(m)) return "–";
  const { factor, unit } = DISTANCE[units];
  const value = m * factor;
  return `${value.toFixed(value < 10 ? 2 : 1)} ${unit}`;
}

export function formatDuration(s: number | null | undefined): string {
  if (s == null || !Number.isFinite(s)) return "–";
  const total = Math.round(s);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const sec = total % 60;
  const mm = String(m).padStart(2, "0");
  const ss = String(sec).padStart(2, "0");
  return h > 0 ? `${h}:${mm}:${ss}` : `${m}:${ss}`;
}

export const SPORT_NAMES: Record<Sport, string> = {
  sailing: "Sailing",
  windsurfing: "Windsurfing",
  motorboating: "Motorboating",
  kayak: "Kayak",
  canoe: "Canoe",
  sup: "Stand-up paddle",
};

export function formatDate(iso: string): string {
  return new Date(iso).toLocaleString(undefined, {
    dateStyle: "medium",
    timeStyle: "short",
  });
}

export const sessionTitle = (session: { title: string | null; sport: Sport }) =>
  session.title ?? SPORT_NAMES[session.sport];

export const distanceUnit = (units: Units) => DISTANCE[units].unit;
export const toDistance = (m: number, units: Units) => m * DISTANCE[units].factor;

/** Whole hours, minutes and seconds of a duration, or null when it is unknown. */
export function durationParts(
  s: number | null | undefined,
): { hours: number; minutes: number; seconds: number } | null {
  if (s == null || !Number.isFinite(s) || s < 0) return null;
  const total = Math.round(s);
  return {
    hours: Math.floor(total / 3600),
    minutes: Math.floor((total % 3600) / 60),
    seconds: total % 60,
  };
}

/**
 * A duration in words, as the app's MetricValue shows it: "1 h 05 min", "49 min", "45 s".
 * Seconds are dropped from a minute up.
 */
export function formatDurationWords(s: number | null | undefined): string {
  const parts = durationParts(s);
  if (!parts) return "–";
  const { hours, minutes, seconds } = parts;
  if (hours > 0) return `${hours} h ${String(minutes).padStart(2, "0")} min`;
  if (minutes > 0) return `${minutes} min`;
  return `${seconds} s`;
}

/** Options for the date formats below; tests pin the locale and time zone. */
export type DateFormatOptions = { locale?: string; timeZone?: string };

/**
 * A session's heading for lists: its title, or for an untitled session its date ("Sat, Jun
 * 12, 2027"), with the sport, date and time in the subtitle ("Windsurfing · 2:20 PM").
 */
export function sessionHeading(
  session: { title: string | null; sport: Sport; startedAt: string },
  { locale, timeZone }: DateFormatOptions = {},
): { title: string; subtitle: string; untitled: boolean } {
  const started = new Date(session.startedAt);
  const sport = SPORT_NAMES[session.sport];
  const day = started.toLocaleDateString(locale, {
    weekday: "short",
    month: "short",
    day: "numeric",
    year: "numeric",
    timeZone,
  });
  const time = started.toLocaleTimeString(locale, { timeStyle: "short", timeZone });
  const title = session.title?.trim();
  if (title) return { title, subtitle: `${sport} · ${day} · ${time}`, untitled: false };
  return { title: day, subtitle: `${sport} · ${time}`, untitled: true };
}
