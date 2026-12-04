import { Pause, Play } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { formatDuration } from "@/lib/format";
import { cn } from "@/lib/utils";

export const REPLAY_RATES = [10, 30, 60, 120] as const;

/** The replay controls' height, px, which the page's placeholder reserves while loading. */
export const REPLAY_CONTROLS_HEIGHT = 96;

/** Replay state: the cursor time (s from start), playing, and the playback rate. */
export function useReplay(endT: number) {
  const [cursorT, setCursorT] = useState(0);
  const [playing, setPlaying] = useState(false);
  const [rate, setRate] = useState<number>(30);
  const frame = useRef<number | null>(null);

  useEffect(() => {
    if (!playing) return;
    let last = performance.now();
    const tick = (now: number) => {
      const dt = ((now - last) / 1000) * rate;
      last = now;
      setCursorT((t) => {
        const next = t + dt;
        if (next >= endT) {
          setPlaying(false);
          return endT;
        }
        return next;
      });
      frame.current = requestAnimationFrame(tick);
    };
    frame.current = requestAnimationFrame(tick);
    return () => {
      if (frame.current !== null) cancelAnimationFrame(frame.current);
    };
  }, [playing, rate, endT]);

  return {
    cursorT,
    playing,
    rate,
    setRate,
    seek: setCursorT,
    toggle: () => {
      if (!playing && cursorT >= endT) setCursorT(0);
      setPlaying(!playing);
    },
  };
}

/**
 * Play, the time, what the cursor reads, and the scrubber, as in the app's replay. `speed`
 * and `heartRate` are formatted values, or null to leave them out.
 */
export function ReplayControls({
  cursorT,
  endT,
  playing,
  rate,
  onToggle,
  onSeek,
  onRate,
  speed,
  heartRate,
}: {
  cursorT: number;
  endT: number;
  playing: boolean;
  rate: number;
  onToggle: () => void;
  onSeek: (t: number) => void;
  onRate: (rate: number) => void;
  speed: string | null;
  heartRate: string | null;
}) {
  return (
    <div style={{ minHeight: REPLAY_CONTROLS_HEIGHT }}>
      <div className="flex items-center gap-3">
        <button
          type="button"
          className="grid size-11 flex-none cursor-pointer place-items-center rounded-full bg-primary text-primary-foreground transition-[filter] hover:brightness-110 [&_svg]:size-5"
          aria-label={playing ? "Pause replay" : "Play replay"}
          onClick={onToggle}
        >
          {playing ? <Pause aria-hidden /> : <Play aria-hidden className="translate-x-px" />}
        </button>
        <span className="text-[15px] tabular-nums">
          <b className="font-semibold">{formatDuration(cursorT)}</b>{" "}
          <span className="text-muted-foreground">/ {formatDuration(endT)}</span>
        </span>
        <span className="ml-auto flex gap-4 text-right">
          {speed !== null && <Reading label="Speed" value={speed} className="text-metric-speed" />}
          {heartRate !== null && (
            <Reading label="Heart rate" value={heartRate} className="text-metric-heart" />
          )}
        </span>
      </div>
      <div className="mt-3 flex items-center gap-3">
        <input
          type="range"
          aria-label="Replay position"
          aria-valuetext={formatDuration(cursorT)}
          className="min-h-11 min-w-0 flex-1 accent-[var(--primary)] sm:min-h-9"
          min={0}
          max={endT}
          step={0.5}
          value={cursorT}
          onChange={(event) => onSeek(Number(event.target.value))}
        />
        <select
          aria-label="Replay speed"
          className="h-11 rounded-[10px] border bg-card px-2 text-sm tabular-nums sm:h-9"
          value={rate}
          onChange={(event) => onRate(Number(event.target.value))}
        >
          {REPLAY_RATES.map((r) => (
            <option key={r} value={r}>
              {r}×
            </option>
          ))}
        </select>
      </div>
    </div>
  );
}

function Reading({ label, value, className }: { label: string; value: string; className: string }) {
  return (
    <span className="grid text-[13px] leading-tight text-muted-foreground">
      {label}
      {/* Not a live region: it changes every frame while playing. */}
      <b className={cn("font-rounded text-lg font-bold tabular-nums", className)}>{value}</b>
    </span>
  );
}
