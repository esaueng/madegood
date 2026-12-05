import { Link, useNavigate, useSearch } from "@tanstack/react-router";
import { ChevronDown } from "lucide-react";
import { useId } from "react";
import { segmentedGroup, segmentedItem } from "@/components/ui/segmented";
import { SPORT_NAMES } from "@/lib/format";
import {
  DATE_RANGES,
  type DateRange,
  type SessionFilters,
  validateSessionsSearch,
} from "@/lib/session-stats";
import { cn } from "@/lib/utils";

/** The filters from the address, from any route under /sessions. */
export const useSessionFilters = (): SessionFilters =>
  validateSessionsSearch(useSearch({ strict: false }) as Record<string, unknown>);

/**
 * The head of Sessions and Statistics: the title, the sport and date filters, and the
 * History / Statistics control (links, since each view has its own address).
 */
export function SessionsHead({ statistics }: { statistics: boolean }) {
  return (
    <div className="flex flex-wrap items-center justify-between gap-4">
      <h1 className="text-[30px] font-extrabold leading-tight tracking-[-0.01em] sm:text-[34px]">
        {statistics ? "Statistics" : "Sessions"}
      </h1>
      <div className="flex flex-wrap items-center gap-2.5">
        <Filters />
        <ViewSwitch statistics={statistics} />
      </div>
    </div>
  );
}

function ViewSwitch({ statistics }: { statistics: boolean }) {
  const filters = useSessionFilters();
  return (
    <nav aria-label="Sessions view" className={segmentedGroup()}>
      {/* Exact: /sessions would otherwise also count as current on /sessions/statistics, and
          the Link would mark both segments with aria-current. */}
      <Link
        to="/sessions"
        search={filters}
        activeOptions={{ exact: true, includeSearch: false }}
        aria-current={statistics ? undefined : "page"}
        className={segmentedItem({ selected: !statistics })}
      >
        History
      </Link>
      <Link
        to="/sessions/statistics"
        search={filters}
        activeOptions={{ includeSearch: false }}
        aria-current={statistics ? "page" : undefined}
        className={segmentedItem({ selected: statistics })}
      >
        Statistics
      </Link>
    </nav>
  );
}

const pill =
  "min-h-11 cursor-pointer appearance-none rounded-full border border-border bg-card py-0 pr-9 pl-4 text-sm font-semibold text-foreground shadow-[0_1px_2px_rgb(0_0_0/0.06)] transition-colors hover:bg-muted sm:min-h-[38px]";

function Filters() {
  const filters = useSessionFilters();
  const navigate = useNavigate();
  const update = (changes: SessionFilters) =>
    navigate({
      to: ".",
      search: (prev: Record<string, unknown>) => ({
        ...prev,
        sport: undefined,
        dates: undefined,
        ...validateSessionsSearch({ ...filters, ...changes }),
      }),
      replace: true,
    });
  return (
    <>
      <FilterPill
        label="Sport"
        value={filters.sport ?? ""}
        options={[["", "All sports"], ...Object.entries(SPORT_NAMES)]}
        onChange={(value) => update({ sport: (value || undefined) as SessionFilters["sport"] })}
      />
      <FilterPill
        label="Dates"
        value={filters.dates ?? "all"}
        options={Object.entries(DATE_RANGES)}
        onChange={(value) => update({ dates: value as DateRange })}
      />
    </>
  );
}

/** A filter as a pill: a native select (keyboard and screen-reader friendly) with a chevron. */
function FilterPill({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: string;
  options: [string, string][];
  onChange: (value: string) => void;
}) {
  const id = useId();
  const active = value !== (options[0]?.[0] ?? "");
  return (
    <span className="relative inline-flex items-center">
      <label htmlFor={id} className="sr-only">
        {label}
      </label>
      <select
        id={id}
        className={cn(pill, active && "border-primary")}
        value={value}
        // Typed loosely: the tests type-check without the DOM library.
        onChange={(e) => onChange((e.target as unknown as { value: string }).value)}
      >
        {options.map(([optionValue, name]) => (
          <option key={optionValue} value={optionValue}>
            {name}
          </option>
        ))}
      </select>
      <ChevronDown
        className="pointer-events-none absolute right-3.5 size-4 text-muted-foreground"
        aria-hidden="true"
      />
    </span>
  );
}
