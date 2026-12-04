import { createElement, isValidElement, type ReactElement, type ReactNode } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { pickCurrentSection } from "../src/client/components/settings/current-section";
import {
  ErrorText,
  SETTINGS_ERROR,
  SETTINGS_NAV_STICKY,
  SettingsGroup,
  SettingsNav,
  settingsSections,
} from "../src/client/components/settings/settings-layout";
import {
  type CenterSource,
  DEFAULT_ZONE_RADIUS_M,
  draftAt,
  type MapCenter,
  settledCenter,
  ZoneActions,
  ZoneControls,
  ZoneDraftRow,
} from "../src/client/components/settings/zone-actions";
import { privacyZonesIntro } from "../src/client/lib/privacy-zones-copy";
import {
  appliedThemePreference,
  applyThemePreference,
  saveThemePreference,
  useDarkTheme,
} from "../src/client/lib/theme";
import settingsSource from "../src/client/routes/settings.tsx?raw";
import stylesCss from "../src/client/styles.css?raw";

// Settings in Night Water (PR 5 of the web overhaul). Components render to strings, as in
// web-shell.test.ts; event handlers are called from the element tree.

/** Every element in a tree, calling function components (no hooks may run in them). */
function elementsOf(node: ReactNode): ReactElement<Record<string, unknown>>[] {
  if (Array.isArray(node)) return node.flatMap(elementsOf);
  if (!isValidElement<Record<string, unknown>>(node)) return [];
  const { type, props } = node;
  if (typeof type === "function" && type.name !== "Button") {
    return elementsOf((type as (p: typeof props) => ReactNode)(props));
  }
  return [node, ...elementsOf(props.children as ReactNode)];
}

const textOfNode = (node: ReactNode): string =>
  Array.isArray(node)
    ? node.map(textOfNode).join("")
    : typeof node === "string"
      ? node
      : isValidElement<{ children?: ReactNode }>(node)
        ? textOfNode(node.props.children)
        : "";

describe("privacy zones copy", () => {
  it("says what zones will do while sharing is off", () => {
    expect(privacyZonesIntro(false)).toBe(
      "Zones are cut out of any session you share once sharing is available. You always see your whole track. Click or tap the map to add a zone.",
    );
  });

  it("keeps the shared-session wording while sharing is on, and no claim until config loads", () => {
    expect(privacyZonesIntro(true)).toContain("Anyone else who opens a shared or public session");
    expect(privacyZonesIntro(undefined)).not.toMatch(/share|private:/);
  });
});

/**
 * A MapLibre map mid-pan: the view keeps easing (a keyboard pan or a fling coasts) until
 * `stop()`, so each read of the center is further along until then.
 */
class CoastingMap implements CenterSource {
  center = { lat: 0.5, lng: -0.25 };
  moving = false;
  stops = 0;
  pan() {
    this.moving = true;
  }
  stop() {
    this.stops += 1;
    this.moving = false;
  }
  getCenter() {
    if (this.moving) this.center = { lat: this.center.lat + 0.01, lng: this.center.lng + 0.01 };
    return { ...this.center };
  }
}

const findButton = (tree: ReactNode, label: string) => {
  const button = elementsOf(tree).find(
    (el) =>
      typeof el.props.onClick === "function" &&
      textOfNode(el.props.children as ReactNode).includes(label),
  );
  if (!button) throw new Error(`No ${label} button`);
  return button.props.onClick as () => void;
};

describe("Add zone at map center", () => {
  const actions = (map: CenterSource | null, onAddAtCenter = vi.fn()) => ({
    map,
    locating: false,
    canLocate: true,
    onAddAtCenter,
    onLocate: vi.fn(),
  });

  it("is a native button, so Enter and Space work, beside Use my location", () => {
    const html = renderToString(createElement(ZoneActions, actions(new CoastingMap())));
    expect(html).toMatch(/<button[^>]*type="button"[^>]*>.*Add zone at map center<\/button>/);
    expect(html).not.toMatch(/<button[^>]*disabled=""[^>]*>.*Add zone at map center/);
    expect(html).toContain("Use my location");
  });

  // Review of #237: the button used the center from the last moveend, so a press while the
  // map still coasted saved the zone short of where the crosshair was.
  it("stops a coasting map and uses the center it shows at that moment", () => {
    const map = new CoastingMap();
    const onAddAtCenter = vi.fn();
    const press = findButton(ZoneActions(actions(map, onAddAtCenter)), "Add zone at map center");
    const loaded = map.getCenter();
    map.pan();
    map.getCenter(); // the pan carries the view on, past where it loaded
    press();
    expect(map.stops).toBe(1);
    const placed = onAddAtCenter.mock.calls[0]?.[0] as MapCenter;
    expect(placed.lat).not.toBe(loaded.lat);
    // Stopped: the crosshair (the map's center from now on), the draft and the saved zone agree.
    const shown = map.getCenter();
    expect(placed).toEqual({ lat: shown.lat, lon: shown.lng });
    expect(draftAt(placed, null)).toMatchObject(placed);
  });

  it("reads the center again on every press", () => {
    const map = new CoastingMap();
    const onAddAtCenter = vi.fn();
    const press = findButton(ZoneActions(actions(map, onAddAtCenter)), "Add zone at map center");
    press();
    map.center = { lat: 0.6, lng: -0.3 };
    press();
    expect(onAddAtCenter.mock.calls.map(([c]) => c)).toEqual([
      { lat: 0.5, lon: -0.25 },
      { lat: 0.6, lon: -0.3 },
    ]);
  });

  it("is disabled until the map has loaded (or when the browser can't show it)", () => {
    const html = renderToString(createElement(ZoneActions, actions(null)));
    expect(html).toMatch(/<button[^>]*disabled=""[^>]*>.*Add zone at map center/);
  });

  it("starts a draft at the center with the default radius, keeping one already chosen", () => {
    const center = { lat: 0.5, lon: -0.25 };
    expect(settledCenter(new CoastingMap())).toEqual(center);
    expect(draftAt(center, null)).toEqual({ ...center, radiusM: DEFAULT_ZONE_RADIUS_M });
    expect(draftAt(center, { lat: 1, lon: 1, radiusM: 2000 })).toEqual({
      ...center,
      radiusM: 2000,
    });
  });
});

// Review of #237: the radius and Add zone controls appeared before the button that started the
// draft, so Tab from "Add zone at map center" or "Use my location" skipped them.
describe("the zone being placed, for keyboard users", () => {
  const draftRow = (focusOnMount: boolean) => ({
    draft: { lat: 0.5, lon: -0.25, radiusM: 500 },
    focusOnMount,
    saving: false,
    error: null,
    onRadius: vi.fn(),
    onSave: vi.fn(),
    onCancel: vi.fn(),
  });
  const controls = (focusOnMount: boolean, draftKey = 1) => ({
    actions: {
      map: new CoastingMap(),
      locating: false,
      canLocate: true,
      onAddAtCenter: vi.fn(),
      onLocate: vi.fn(),
    },
    draft: draftRow(focusOnMount),
    draftKey,
  });

  it("comes after both buttons that start it, so Tab moves on into it", () => {
    const html = renderToString(createElement(ZoneControls, controls(true)));
    const at = (text: string) => html.indexOf(text);
    expect(at("Add zone at map center")).toBeGreaterThan(-1);
    expect(at("Use my location")).toBeGreaterThan(at("Add zone at map center"));
    expect(at("<select")).toBeGreaterThan(at("Use my location"));
    expect(at(">Add zone</button>")).toBeGreaterThan(at("<select"));
  });

  it("puts focus on the radius when a button started it, and not after a map click", () => {
    const select = (focusOnMount: boolean) =>
      elementsOf(ZoneDraftRow(draftRow(focusOnMount))).find((el) => el.type === "select");
    expect(select(true)?.props.autoFocus).toBe(true);
    expect(select(false)?.props.autoFocus).toBe(false);
  });

  it("remounts the row for each button press, so a second press focuses it again", () => {
    const rowKey = (draftKey: number) => {
      const fragment = ZoneControls(controls(true, draftKey)) as ReactElement<{
        children: ReactNode[];
      }>;
      const row = fragment.props.children[1];
      return isValidElement(row) ? row.key : null;
    };
    expect(rowKey(1)).toBe("1");
    expect(rowKey(2)).toBe("2");
  });
});

describe("Settings errors", () => {
  it("use the destructive token and are announced", () => {
    const html = renderToString(createElement(ErrorText, null, "Could not save. Try again."));
    expect(html).toMatch(/^<p role="alert" class="[^"]*\btext-destructive\b/);
    expect(SETTINGS_ERROR).toContain("text-destructive");
  });

  it("never use raw red classes", () => {
    expect(settingsSource).not.toMatch(/\b(text|bg|border)-red-\d/);
    // Every alert in the page goes through ErrorText (status messages are role="status").
    expect(settingsSource).not.toMatch(/role="alert"/);
  });

  it("give Delete account a destructive caption", () => {
    const html = renderToString(
      createElement(
        SettingsGroup,
        { id: "delete-account", title: "Delete account", danger: true },
        "x",
      ),
    );
    expect(html).toMatch(/<h2 id="delete-account-heading" class="[^"]*\btext-destructive\b/);
  });
});

describe("Settings section nav", () => {
  const sectionIds = (sharing: boolean) => settingsSections({ sharing }).map((s) => s.id);

  it("lists the sections in order, with Sharing only while it is available", () => {
    expect(settingsSections({ sharing: false }).map((s) => s.label)).toEqual([
      "Account",
      "Units",
      "Appearance",
      "Privacy zones",
      "Heart rate",
      "Your data",
      "Delete account",
    ]);
    expect(sectionIds(true)).toContain("sharing");
    expect(sectionIds(true)).toContain("public-profile");
  });

  it("links each chip to a section the page renders", () => {
    const html = renderToString(
      createElement(SettingsNav, {
        sections: settingsSections({ sharing: true }),
        current: "account",
      }),
    );
    expect(html).toMatch(/^<nav aria-label="Settings sections"/);
    const hrefs = [...html.matchAll(/href="#([^"]+)"/g)].map((m) => m[1]);
    expect(hrefs).toEqual(sectionIds(true));
    for (const id of hrefs) {
      // A SettingsGroup with this id, or the component that renders one.
      expect(settingsSource).toMatch(new RegExp(`<SettingsGroup id="${id}"`));
    }
    // The section in view is marked current.
    expect(html).toMatch(/aria-current="true"[^>]*>Account</);
  });

  it("puts a section's caption under the section's anchor", () => {
    const html = renderToString(createElement(SettingsGroup, { id: "units", title: "Units" }, "x"));
    expect(html).toMatch(/^<section id="units" aria-labelledby="units-heading">/);
  });

  it("clears the 60 px sticky top bar, for the nav and for the anchor targets", () => {
    const top = Number(/lg:top-\[(\d+)px\]/.exec(SETTINGS_NAV_STICKY)?.[1]);
    expect(top).toBeGreaterThanOrEqual(60);
    const padding = /html\s*\{[^}]*scroll-padding-top:\s*calc\(60px \+ 1rem\)/.exec(stylesCss);
    expect(padding).not.toBeNull();
  });

  // Review of #237: renaming the sections broke /settings#export-data and
  // /settings#delete-account, which /app/settings also forwards.
  it("keeps the anchors older links use", () => {
    expect(sectionIds(false)).toEqual(expect.arrayContaining(["export-data", "delete-account"]));
    expect(sectionIds(true)).toContain("sharing");
    // The old Sharing heading's id is still the Sharing caption's.
    const html = renderToString(
      createElement(SettingsGroup, { id: "sharing", title: "Sharing" }, "x"),
    );
    expect(html).toContain('id="sharing-heading"');
  });
});

describe("the section in view", () => {
  const boxes = (tops: number[], height = 300) =>
    ["account", "units", "export-data", "delete-account"].map((id, i) => ({
      id,
      top: tops[i] ?? 0,
      bottom: (tops[i] ?? 0) + height,
    }));

  it("is the last section whose top passed the line under the top bar", () => {
    const sections = boxes([-500, 40, 400, 800]);
    expect(pickCurrentSection({ sections, viewportHeight: 900, atBottom: false, hash: "" })).toBe(
      "units",
    );
  });

  it("is a section chosen from the nav at the bottom of the page while it is on screen", () => {
    const sections = boxes([-900, -500, 200, 560]);
    expect(
      pickCurrentSection({ sections, viewportHeight: 900, atBottom: true, hash: "export-data" }),
    ).toBe("export-data");
  });

  // Review of #237: choosing Account, then scrolling to the bottom, left Account current
  // because a section entirely above the viewport still counted as visible.
  it("is never a chosen section that has scrolled away above the top bar", () => {
    const sections = boxes([-2000, -1500, 200, 560]);
    expect(
      pickCurrentSection({ sections, viewportHeight: 900, atBottom: true, hash: "account" }),
    ).toBe("delete-account");
    // Only its last pixels under the 60 px bar: hidden, so not current either.
    const tucked = boxes([-250, -1500, 200, 560]);
    expect(
      pickCurrentSection({
        sections: tucked,
        viewportHeight: 900,
        atBottom: true,
        hash: "account",
      }),
    ).toBe("delete-account");
  });
});

/** Renders "dark" or "light" from useDarkTheme. */
const DarkProbe = () => (useDarkTheme() ? "dark" : "light");

// Review of #237: with storage blocked, picking Dark applied it to the page but a newly
// mounted map read storage, fell back to System and drew light zones.
describe("useDarkTheme", () => {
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
  const g = globalThis as Record<string, unknown>;

  function renderWith(root: { dataset: Record<string, string | undefined> }, systemDark: boolean) {
    g.document = { documentElement: root };
    g.matchMedia = () => ({
      matches: systemDark,
      addEventListener() {},
      removeEventListener() {},
    });
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      get() {
        throw new Error("SecurityError");
      },
    });
    try {
      return renderToString(createElement(DarkProbe));
    } finally {
      delete g.document;
      delete g.matchMedia;
      delete (globalThis as { localStorage?: unknown }).localStorage;
    }
  }

  it("follows the theme applied to the page when storage refused to save it", () => {
    const root: { dataset: Record<string, string | undefined> } = { dataset: {} };
    expect(saveThemePreference("dark", blocked)).toBe(false);
    applyThemePreference("dark", root);
    expect(appliedThemePreference(root)).toBe("dark");
    expect(renderWith(root, false)).toBe("dark");
  });

  it("follows the system setting under System, and Light over a dark system", () => {
    expect(renderWith({ dataset: {} }, true)).toBe("dark");
    expect(renderWith({ dataset: {} }, false)).toBe("light");
    expect(renderWith({ dataset: { theme: "light" } }, true)).toBe("light");
  });
});
