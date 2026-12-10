import { Monitor, Moon, Sun } from "lucide-react";
import { type ThemePreference, useThemePreference } from "@/lib/theme";
import { cn } from "@/lib/utils";
import { Segmented, type SegmentedOption } from "./segmented";

const OPTIONS: readonly SegmentedOption<ThemePreference>[] = [
  { value: "system", label: "System theme", icon: <Monitor className="size-4" />, iconOnly: true },
  { value: "light", label: "Light theme", icon: <Sun className="size-4" />, iconOnly: true },
  { value: "dark", label: "Dark theme", icon: <Moon className="size-4" />, iconOnly: true },
];

const LABELLED: readonly SegmentedOption<ThemePreference>[] = [
  { value: "system", label: "System", icon: <Monitor className="size-4" /> },
  { value: "light", label: "Light", icon: <Sun className="size-4" /> },
  { value: "dark", label: "Dark", icon: <Moon className="size-4" /> },
];

/**
 * System / Light / Dark. `compact` (the top bar) shows round icon buttons with their names for
 * screen readers and as tooltips; `labelled` (Settings > Appearance) shows the words too.
 */
export function ThemeSwitch({
  variant = "compact",
  className,
  itemClassName,
}: {
  variant?: "compact" | "labelled";
  className?: string;
  /** Extra segment classes for the `labelled` variant (tighter padding in a narrow column). */
  itemClassName?: string;
}) {
  const [preference, setPreference] = useThemePreference();
  const compact = variant === "compact";
  return (
    <Segmented
      label="Theme"
      value={preference}
      options={compact ? OPTIONS : LABELLED}
      onChange={setPreference}
      fill={!compact}
      className={cn(compact && "rounded-full", className)}
      itemClassName={
        compact ? "size-11 rounded-full px-0 sm:size-[34px] sm:min-h-0" : itemClassName
      }
    />
  );
}
