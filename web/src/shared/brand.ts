// Breaking Crest in a 100 × 100 box. Run pnpm -C web og:render --icons after changing it.
export const WAVE =
  "M5 71 C22 58 18 22 39 22 C53 22 49 43 43 48 C46 35 34 33 31 47 C28 61 20 72 5 71Z M35 45 C37 55 44 58 50 48 C57 37 62 28 74 28 C82 28 86 34 85 40 C77 34 72 59 96 65 C75 71 67 57 68 44 C62 47 57 72 43 72 C33 72 31 56 35 45Z";

export const LAGOON = "#2387A6";
export const DEEP_SEA = "#04243A";
export const PEARL = "#F4F5F2";

export const iconGradient = `<linearGradient id="logo-bg" x1="0" y1="0" x2="0" y2="1">
  <stop stop-color="${LAGOON}"/>
  <stop offset="1" stop-color="${DEEP_SEA}"/>
</linearGradient>`;

export function iconArtwork(rounded: boolean): string {
  return `<rect width="100" height="100" rx="${rounded ? 22 : 0}" fill="url(#logo-bg)"/>
<path fill="${PEARL}" d="${WAVE}"/>`;
}
