// Kept apart from the map so pages (and tests) can use these without loading MapLibre.

/**
 * Track colors from slow to fast: the app's Theme.speedScale (blue, teal, green, yellow,
 * coral), one per bin of lib/track's speedBin. Unknown speed draws in SPEED_UNKNOWN_COLOR.
 */
export const SPEED_SCALE = ["#2973B3", "#1A9E9E", "#8CBD4D", "#F5B833", "#EE7B57"] as const;
export const SPEED_UNKNOWN_COLOR = "#8a8f98";

/**
 * Options for the track's GeoJSON source. MapLibre simplifies lines by default (0.375 px),
 * which at low zoom can draw a small detour as a shortcut through a privacy zone the server
 * checked fix by fix. Anyone but the owner sees the line exactly as served.
 */
export const trackSourceOptions = (isOwner: boolean): { tolerance?: number } =>
  isOwner ? {} : { tolerance: 0 };
