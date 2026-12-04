import { createElement } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import indexHtml from "../index.html?raw";
import { AppleWeatherMark } from "../src/client/components/apple-weather-mark";
import { SPEED_SCALE } from "../src/client/components/session/colors";
import { SpeedLegend } from "../src/client/components/session/speed-legend";
import { buttonVariants } from "../src/client/components/ui/button";
import {
  MetricNumber,
  MetricValue,
  splitMetricValue,
} from "../src/client/components/ui/metric-value";
import { NotForNavigation } from "../src/client/components/ui/not-for-navigation";
import { Segmented, segmentedItem } from "../src/client/components/ui/segmented";
import { SportBadge } from "../src/client/components/ui/sport-badge";
import { ThemeSwitch } from "../src/client/components/ui/theme-switch";
import { formatDistance, formatDuration, formatSpeed } from "../src/client/lib/format";
import { TOP_BAR_HEIGHT } from "../src/client/lib/layout";
import {
  applyThemePreference,
  readThemePreference,
  saveThemePreference,
  THEME_BOOT_SCRIPT,
  THEME_STORAGE_KEY,
} from "../src/client/lib/theme";
import { cn } from "../src/client/lib/utils";
import stylesCss from "../src/client/styles.css?raw";

// The Night Water shell (tokens, theme, ui/ components). Components render to strings; the
// theme helpers take their storage and root element, so no browser is needed.

/** The text a page reads as, from the Workers runtime's HTML parser (comments aren't text). */
async function textOf(html: string): Promise<string> {
  let text = "";
  await new HTMLRewriter()
    .on("*", {
      text(chunk) {
        text += chunk.text;
      },
    })
    .transform(new Response(html))
    .text();
  return text;
}

class MemoryStorage {
  values = new Map<string, string>();
  getItem(key: string) {
    return this.values.get(key) ?? null;
  }
  setItem(key: string, value: string) {
    this.values.set(key, value);
  }
  removeItem(key: string) {
    this.values.delete(key);
  }
}

const blocked = {
  getItem(): string | null {
    throw new Error("SecurityError");
  },
  setItem() {
    throw new Error("QuotaExceededError");
  },
  removeItem() {
    throw new Error("SecurityError");
  },
};

describe("theme preference", () => {
  it("defaults to System and keeps a choice across reloads", () => {
    const storage = new MemoryStorage();
    expect(readThemePreference(storage)).toBe("system");
    expect(saveThemePreference("dark", storage)).toBe(true);
    expect(readThemePreference(storage)).toBe("dark");
    expect(storage.getItem(THEME_STORAGE_KEY)).toBe("dark");
    saveThemePreference("light", storage);
    expect(readThemePreference(storage)).toBe("light");
  });

  it("clears the key for System, so the system setting decides again", () => {
    const storage = new MemoryStorage();
    saveThemePreference("dark", storage);
    saveThemePreference("system", storage);
    expect(storage.values.has(THEME_STORAGE_KEY)).toBe(false);
    expect(readThemePreference(storage)).toBe("system");
  });

  it("ignores values it didn't write", () => {
    const storage = new MemoryStorage();
    storage.setItem(THEME_STORAGE_KEY, "sepia");
    expect(readThemePreference(storage)).toBe("system");
  });

  it("falls back to System when storage is blocked or missing, without throwing", () => {
    expect(readThemePreference(blocked)).toBe("system");
    expect(saveThemePreference("dark", blocked)).toBe(false);
    expect(readThemePreference(null)).toBe("system");
    expect(saveThemePreference("dark", null)).toBe(false);
  });

  it("sets data-theme for Light and Dark and removes it for System", () => {
    const root = { dataset: {} as Record<string, string | undefined> };
    applyThemePreference("dark", root);
    expect(root.dataset.theme).toBe("dark");
    applyThemePreference("light", root);
    expect(root.dataset.theme).toBe("light");
    applyThemePreference("system", root);
    expect("theme" in root.dataset).toBe(false);
  });
});

describe("pre-paint theme script", () => {
  it("is inline in index.html before the app's module", () => {
    const script = `<script>${THEME_BOOT_SCRIPT}</script>`;
    expect(indexHtml).toContain(script);
    expect(indexHtml.indexOf(script)).toBeLessThan(indexHtml.indexOf('type="module"'));
    expect(indexHtml.indexOf(script)).toBeLessThan(indexHtml.indexOf("</head>"));
  });

  // The same rule as readThemePreference and applyThemePreference, run as the page runs it.
  const run = (storage: unknown) => {
    const documentElement = { dataset: {} as Record<string, string | undefined> };
    new Function("localStorage", "document", THEME_BOOT_SCRIPT)(storage, { documentElement });
    return documentElement.dataset.theme;
  };

  it("applies a saved Light or Dark and nothing else", () => {
    const storage = new MemoryStorage();
    expect(run(storage)).toBeUndefined();
    storage.setItem(THEME_STORAGE_KEY, "dark");
    expect(run(storage)).toBe("dark");
    storage.setItem(THEME_STORAGE_KEY, "light");
    expect(run(storage)).toBe("light");
    storage.setItem(THEME_STORAGE_KEY, "system");
    expect(run(storage)).toBeUndefined();
  });

  it("never throws when storage is blocked", () => {
    expect(() => run(blocked)).not.toThrow();
    expect(run(blocked)).toBeUndefined();
  });
});

describe("MetricValue", () => {
  it("splits a value into number and unit, as the app does", () => {
    expect(splitMetricValue("4.84 nm")).toEqual([
      { kind: "number", text: "4.84" },
      { kind: "unit", text: "nm" },
    ]);
    expect(splitMetricValue("1 h 46 min")).toEqual([
      { kind: "number", text: "1" },
      { kind: "unit", text: "h" },
      { kind: "number", text: "46" },
      { kind: "unit", text: "min" },
    ]);
    expect(splitMetricValue("12.3 km/h")).toEqual([
      { kind: "number", text: "12.3" },
      { kind: "unit", text: "km/h" },
    ]);
    expect(splitMetricValue("142 bpm")).toEqual([
      { kind: "number", text: "142" },
      { kind: "unit", text: "bpm" },
    ]);
  });

  it("keeps clock times and the missing-value dash as one number", () => {
    expect(splitMetricValue("1:02:03")).toEqual([{ kind: "number", text: "1:02:03" }]);
    expect(splitMetricValue("–")).toEqual([{ kind: "number", text: "–" }]);
    expect(splitMetricValue("")).toEqual([{ kind: "number", text: "–" }]);
    expect(splitMetricValue("12")).toEqual([{ kind: "number", text: "12" }]);
  });

  it("splits what lib/format produces", () => {
    expect(splitMetricValue(formatDistance(8963.7, "nautical"))).toEqual([
      { kind: "number", text: "4.84" },
      { kind: "unit", text: "nm" },
    ]);
    expect(splitMetricValue(formatSpeed(null, "metric"))).toEqual([{ kind: "number", text: "–" }]);
    expect(splitMetricValue(formatDuration(6360)).map((p) => p.kind)).toEqual(["number"]);
  });

  it("renders a colored caption over the value, and reads as the original text", async () => {
    const html = renderToString(
      createElement(MetricValue, { label: "Distance", value: "4.84 nm", metric: "distance" }),
    );
    expect(html).toMatch(/<dt class="[^"]*text-metric-distance[^"]*">Distance<\/dt>/);
    expect(html).toContain("font-rounded tabular-nums");
    expect(await textOf(html)).toBe("Distance4.84 nm");
  });

  it("mutes the caption of a count without a metric", () => {
    const html = renderToString(createElement(MetricValue, { label: "Sessions", value: "8" }));
    expect(html).toMatch(/<dt class="[^"]*text-muted-foreground/);
  });

  it("sizes numbers per size and keeps units smaller", () => {
    const lg = renderToString(createElement(MetricNumber, { value: "1 h 46 min", size: "lg" }));
    expect(lg).toContain("text-[34px]");
    const card = renderToString(createElement(MetricNumber, { value: "1 h 46 min", size: "card" }));
    expect(card).toContain("text-[19px]");
    expect(card).toContain("text-xs");
  });
});

describe("Segmented", () => {
  it("is a named group of toggle buttons with the current one pressed", () => {
    const html = renderToString(
      createElement(Segmented, {
        label: "Units",
        value: "metric",
        options: [
          { value: "nautical", label: "Nautical" },
          { value: "metric", label: "Metric" },
        ],
        onChange: () => {},
      }),
    );
    expect(html).toMatch(/^<fieldset/);
    expect(html).toContain('<legend class="sr-only">Units</legend>');
    expect(html).toMatch(/aria-pressed="false"[^>]*>Nautical/);
    expect(html).toMatch(/aria-pressed="true"[^>]*>Metric/);
    expect(html.match(/type="button"/g)).toHaveLength(2);
  });

  // Review of #234: the raised fill alone was about 1.1:1 against the track.
  it("marks the selected segment with an accent ring, not only a fill", () => {
    expect(segmentedItem({ selected: true })).toContain("ring-primary");
    expect(segmentedItem({ selected: false })).not.toContain("ring-");
  });
});

describe("ThemeSwitch", () => {
  it("offers System, Light and Dark by name, with System chosen by default", () => {
    const html = renderToString(createElement(ThemeSwitch));
    expect(html).toContain('<legend class="sr-only">Theme</legend>');
    for (const name of ["System theme", "Light theme", "Dark theme"]) {
      expect(html).toContain(`title="${name}"`);
      expect(html).toContain(`<span class="sr-only">${name}</span>`);
    }
    expect(html).toMatch(/aria-pressed="true"[^>]*title="System theme"/);
  });

  it("shows the words in the labelled variant", () => {
    const html = renderToString(createElement(ThemeSwitch, { variant: "labelled" }));
    expect(html).toMatch(/>System<\/button>/);
    expect(html).not.toContain('sr-only">System');
  });
});

describe("buttons", () => {
  const VARIANTS = ["default", "secondary", "outline", "destructive", "ghost", "link"] as const;
  const SIZES = ["default", "sm", "lg", "icon"] as const;

  // Review of #234: `link` dropped the 44 px minimum. Classes merge as <Button> merges them.
  it("are at least 44 px tall on phones in every variant and size", () => {
    for (const variant of VARIANTS) {
      for (const size of SIZES) {
        const classes = cn(buttonVariants({ variant, size })).split(/\s+/);
        const phoneTarget = classes.some((c) => ["min-h-11", "min-h-12", "size-11"].includes(c));
        expect(phoneTarget, `${variant} ${size}`).toBe(true);
        expect(classes, `${variant} ${size}`).not.toContain("min-h-0");
      }
    }
  });

  it("have the variants the pages use, and no per-variant focus ring", () => {
    for (const variant of [
      "default",
      "secondary",
      "outline",
      "destructive",
      "ghost",
      "link",
    ] as const) {
      expect(buttonVariants({ variant })).not.toMatch(/focus-visible:|ring-/);
    }
    expect(buttonVariants({ variant: "destructive" })).toContain("text-destructive");
  });
});

describe("Not for navigation", () => {
  it("is a corner pill on maps and a full-width strip on thumbnails", () => {
    const pill = renderToString(createElement(NotForNavigation));
    expect(pill).toContain("Not for navigation");
    expect(pill).toContain("rounded-full");
    const strip = renderToString(createElement(NotForNavigation, { variant: "strip" }));
    expect(strip).toContain("Not for navigation");
    expect(strip).toContain("inset-x-0 bottom-0");
  });
});

describe("SportBadge", () => {
  it("is decorative beside a title, and named when it stands alone", () => {
    const quiet = renderToString(createElement(SportBadge, { sport: "kayak" }));
    expect(quiet).toContain('aria-hidden="true"');
    expect(quiet).not.toContain("aria-label");
    const named = renderToString(createElement(SportBadge, { sport: "sup", labelled: true }));
    expect(named).toContain('role="img"');
    expect(named).toContain('aria-label="Stand-up paddle"');
  });
});

describe("track colors", () => {
  it("are the app's five-step speed scale", () => {
    expect(SPEED_SCALE).toEqual(["#2973B3", "#1A9E9E", "#8CBD4D", "#F5B833", "#EE7B57"]);
  });
});

describe("speed legend", () => {
  it("runs from the low to the high speed across all five colors", async () => {
    const html = renderToString(
      createElement(SpeedLegend, {
        range: { low: 1852 / 3600, high: (5 * 1852) / 3600 },
        units: "nautical",
      }),
    );
    expect(await textOf(html)).toBe("1.05.0+ kn");
    expect(html).toContain(SPEED_SCALE.join(", "));
  });

  // Review of #234: a steady session drew in the middle color only but showed all five.
  it("shows one swatch and one speed for a session at a steady speed", async () => {
    const html = renderToString(
      createElement(SpeedLegend, {
        range: { low: 3 * (1852 / 3600), high: 3 * (1852 / 3600) },
        units: "nautical",
      }),
    );
    expect(await textOf(html)).toBe("3.0 kn");
    expect(html).not.toContain("linear-gradient");
    expect(html).toContain(`background:${SPEED_SCALE[2]}`);
  });
});

describe("following the chosen theme", () => {
  // Review of #234: a <picture media="(prefers-color-scheme)"> followed the system, so the
  // wordmark was black on near-black with the site set to Dark on a light system.
  it("shows the Apple Weather wordmark for the site's theme, keeping the link and alt", () => {
    const html = renderToString(createElement(AppleWeatherMark));
    expect(html).not.toContain("<source");
    expect(html).toContain(
      'href="https://developer.apple.com/weatherkit/data-source-attribution/"',
    );
    expect(html).toMatch(/src="\/apple-weather-light.png"[^>]*class="dark:hidden"/);
    expect(html).toMatch(/src="\/apple-weather-dark.png"[^>]*class="hidden dark:inline"/);
    expect(html.match(/alt="Apple Weather attribution"/g)).toHaveLength(2);
  });

  it("leaves prefers-color-scheme to styles.css, which also honours data-theme", () => {
    const sources = import.meta.glob("../src/client/**/*.{ts,tsx}", {
      query: "?raw",
      import: "default",
      eager: true,
    }) as Record<string, string>;
    expect(Object.keys(sources).length).toBeGreaterThan(20);
    const offenders = Object.entries(sources)
      .filter(
        ([path, text]) => !path.endsWith("/lib/theme.ts") && /prefers-color-scheme/.test(text),
      )
      .map(([path]) => path);
    expect(offenders).toEqual([]);
    // Every system-dark rule in the stylesheet is guarded by :not([data-theme="light"]).
    const blocks = stylesCss.split("@media (prefers-color-scheme: dark)").slice(1);
    expect(blocks.length).toBeGreaterThan(0);
    for (const block of blocks) expect(block.slice(0, 120)).toContain(':not([data-theme="light"])');
  });
});

describe("sticky top bar", () => {
  // Review of #234: the 60 px bar covered /support#delete-account's question.
  it("keeps anchor and scrollIntoView targets below the bar at every width", () => {
    expect(TOP_BAR_HEIGHT).toBe("h-[60px]");
    expect(stylesCss).toMatch(/html\s*\{\s*scroll-padding-top:\s*calc\(60px \+ 1rem\);/);
  });
});
