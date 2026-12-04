import { describe, expect, it } from "vitest";
import { isMapUnavailableError } from "../src/client/lib/map-support";

// MapLibre GL 6 throws this from the Map constructor when WebGL 2 is unavailable
// (src/util/gpu_initialization_error.ts); react-map-gl hands it to onError.
class GPUInitializationError extends Error {
  constructor() {
    super("WebGL2 is required to display this map.");
    this.name = "GPUInitializationError";
  }
}

describe("isMapUnavailableError", () => {
  it("recognizes MapLibre's WebGL 2 initialization error", () => {
    expect(isMapUnavailableError(new GPUInitializationError())).toBe(true);
  });

  it("leaves other map errors to the console", () => {
    expect(isMapUnavailableError(new Error("Failed to load tile"))).toBe(false);
    expect(isMapUnavailableError({ name: "GPUInitializationError" })).toBe(false);
    expect(isMapUnavailableError(undefined)).toBe(false);
  });
});
