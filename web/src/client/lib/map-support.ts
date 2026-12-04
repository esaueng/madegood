/**
 * MapLibre GL 6 draws with WebGL 2 only. When the browser can't create a WebGL 2
 * context, the Map constructor throws a `GPUInitializationError`, which react-map-gl
 * passes to `onError`. The map would otherwise stay a blank panel.
 */
export function isMapUnavailableError(error: unknown): boolean {
  return error instanceof Error && error.name === "GPUInitializationError";
}

export const MAP_UNAVAILABLE_MESSAGE =
  "This browser can't show the map. It needs WebGL 2, which is turned off or not supported here.";
