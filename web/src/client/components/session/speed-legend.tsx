import type { Units } from "@/lib/domain";
import { speedUnit, toSpeed } from "@/lib/format";
import { SPEED_BINS, type SpeedRange, speedBin } from "@/lib/track";
import { SPEED_SCALE } from "./colors";

/**
 * The track colors' key. The colors run from the 5th to the 97th percentile speed (lib/track's
 * speedScaleRange); a session at one steady speed draws in the middle color only, so the key
 * shows that one swatch and speed.
 */
export function SpeedLegend({ range, units }: { range: SpeedRange; units: Units }) {
  const unit = speedUnit(units);
  if (!(range.high > range.low)) {
    const color = SPEED_SCALE[speedBin(range.low, range)] ?? SPEED_SCALE[SPEED_BINS >> 1];
    return (
      <div className="flex items-center gap-2 text-xs text-muted-foreground">
        <span
          data-swatch=""
          className="size-3 flex-none rounded-full"
          style={{ background: color }}
          aria-hidden
        />
        <span>
          {toSpeed(range.low, units).toFixed(1)} {unit}
        </span>
      </div>
    );
  }
  return (
    <div className="flex items-center gap-2 text-xs text-muted-foreground">
      <span>{toSpeed(range.low, units).toFixed(1)}</span>
      <span
        className="h-2 flex-1 rounded-full sm:max-w-64"
        style={{ background: `linear-gradient(to right, ${SPEED_SCALE.join(", ")})` }}
        aria-hidden
      />
      <span>
        {toSpeed(range.high, units).toFixed(1)}+ {unit}
      </span>
    </div>
  );
}
