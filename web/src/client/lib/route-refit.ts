/**
 * When the session map refits the route to its bounds after its container changes size (a
 * window resized within a layout, or across a breakpoint). Requests are debounced, and once
 * the person has panned or zoomed, the map is theirs: nothing refits it any more.
 * Pure and timer-injectable, so tests drive it without a browser.
 */

type Timers = {
  setTimeout: (callback: () => void, ms: number) => unknown;
  clearTimeout: (handle: unknown) => void;
};

const defaultTimers: Timers = {
  setTimeout: (callback, ms) => globalThis.setTimeout(callback, ms),
  clearTimeout: (handle) => globalThis.clearTimeout(handle as ReturnType<typeof setTimeout>),
};

/** How long a resize must settle before the route is refitted, ms. */
export const REFIT_DELAY_MS = 150;

export class RouteRefit {
  private pending: unknown = null;
  private moved = false;

  constructor(
    private readonly refit: () => void,
    private readonly delayMs = REFIT_DELAY_MS,
    private readonly timers: Timers = defaultTimers,
  ) {}

  /** Whether the person has moved the map (refits stop for good). */
  get userMoved(): boolean {
    return this.moved;
  }

  /** Asks for a refit once things settle; the latest request wins. */
  request(): void {
    if (this.moved) return;
    this.cancel();
    this.pending = this.timers.setTimeout(() => {
      this.pending = null;
      if (!this.moved) this.refit();
    }, this.delayMs);
  }

  /** The person panned, zoomed or used a zoom button. */
  markUserMoved(): void {
    this.moved = true;
    this.cancel();
  }

  dispose(): void {
    this.cancel();
  }

  private cancel(): void {
    if (this.pending !== null) this.timers.clearTimeout(this.pending);
    this.pending = null;
  }
}

/**
 * Whether a MapLibre move event came from the person (a drag, wheel or pinch carries the DOM
 * event that caused it); the map's own fits don't.
 */
export const isUserMove = (event: { originalEvent?: unknown }): boolean =>
  event.originalEvent != null;
