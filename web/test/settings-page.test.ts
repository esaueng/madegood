import { createElement, isValidElement, type ReactElement, type ReactNode } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import {
  ErrorText,
  SETTINGS_ERROR,
  SETTINGS_NAV_STICKY,
  SettingsGroup,
  SettingsNav,
  settingsSections,
} from "../src/client/components/settings/settings-layout";
import {
  DEFAULT_ZONE_RADIUS_M,
  draftAt,
  ZoneActions,
} from "../src/client/components/settings/zone-actions";
import { privacyZonesIntro } from "../src/client/lib/privacy-zones-copy";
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

describe("Add zone at map center", () => {
  const center = { lat: 0.5, lon: -0.25 };
  const props = {
    center,
    locating: false,
    canLocate: true,
    onAddAtCenter: vi.fn(),
    onLocate: vi.fn(),
  };

  it("is a native button, so Enter and Space work, beside Use my location", () => {
    const html = renderToString(createElement(ZoneActions, props));
    expect(html).toMatch(/<button[^>]*type="button"[^>]*>.*Add zone at map center<\/button>/);
    expect(html).not.toMatch(/<button[^>]*disabled=""[^>]*>.*Add zone at map center/);
    expect(html).toContain("Use my location");
  });

  it("places a zone at the map's center when pressed", () => {
    const onAddAtCenter = vi.fn();
    const button = elementsOf(ZoneActions({ ...props, onAddAtCenter })).find(
      (el) =>
        typeof el.props.onClick === "function" &&
        textOfNode(el.props.children as ReactNode).includes("Add zone at map center"),
    );
    if (!button) throw new Error("No Add zone at map center button");
    (button.props.onClick as () => void)();
    expect(onAddAtCenter).toHaveBeenCalledWith(center);
  });

  it("is disabled until the map has a center (not loaded, or no WebGL)", () => {
    const html = renderToString(createElement(ZoneActions, { ...props, center: null }));
    expect(html).toMatch(/<button[^>]*disabled=""[^>]*>.*Add zone at map center/);
  });

  it("starts a draft at the center with the default radius, keeping one already chosen", () => {
    expect(draftAt(center, null)).toEqual({ ...center, radiusM: DEFAULT_ZONE_RADIUS_M });
    expect(draftAt(center, { lat: 1, lon: 1, radiusM: 2000 })).toEqual({
      ...center,
      radiusM: 2000,
    });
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
      createElement(SettingsGroup, { id: "delete", title: "Delete account", danger: true }, "x"),
    );
    expect(html).toMatch(/<h2 id="delete-heading" class="[^"]*\btext-destructive\b/);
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
});
