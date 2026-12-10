import { createElement } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import {
  DownloadButton,
  type DownloadState,
  downloadNote,
} from "../src/client/components/download-button";
import { HomePage } from "../src/client/components/home-page";
import {
  HERO_PHONE,
  HERO_WATCH,
  type Screenshot,
  SEE_IT,
  ThemedScreenshot,
} from "../src/client/components/themed-screenshot";
import { LOGO_LINK, NAV_LINK } from "../src/client/lib/layout";
import { resolveTheme } from "../src/client/lib/theme";
import rootSource from "../src/client/routes/__root.tsx?raw";

// The landing page in Night Water: the three DOWNLOAD_URL states, the screenshots' alt text,
// and the top bar's phone targets.

/** Renders the home page in one download state: set, unset (null) or loading (undefined). */
function renderHome(download: DownloadState) {
  return renderToString(createElement(HomePage, { download }));
}

const APP_STORE = { url: "https://apps.apple.com/app/id1", store: "app-store" } as const;

/** The `alt` of every <img> in some HTML, in order. */
function alts(html: string): string[] {
  return [...html.matchAll(/<img\b[^>]*?\balt="([^"]*)"/g)].map((m) =>
    (m[1] ?? "").replaceAll("&#x27;", "'").replaceAll("&quot;", '"').replaceAll("&amp;", "&"),
  );
}

describe("landing page download", () => {
  it("shows no button, only a plain line, while DOWNLOAD_URL is unset", () => {
    const html = renderHome(null);
    expect(html).not.toContain("Download on the App Store");
    expect(html).not.toContain("TestFlight");
    expect(html).not.toMatch(/border-dashed/);
    expect(html).toContain(
      "Coming soon to the App Store. Needs iOS 26, and watchOS 26 for the watch app.",
    );
    expect(html).toContain("Until then, you can build it from the source.");
    // GitHub stays in the hero and on the download card.
    expect(html.match(/href="https:\/\/github.com\/esaueng\/madegood"/g)).toHaveLength(2);
  });

  it("links to the App Store in the hero and on the download card once it is set", () => {
    const html = renderHome(APP_STORE);
    expect(html.match(/href="https:\/\/apps.apple.com\/app\/id1"/g)).toHaveLength(2);
    expect(html.match(/Download on the App Store/g)).toHaveLength(2);
    expect(html).toContain("Free. Needs iOS 26, and watchOS 26 for the watch app.");
    expect(html).toContain("Free on the App Store. Needs iOS 26");
    expect(html).not.toContain("Coming soon");
  });

  it("says it is checking, with no button and no promise, while the configuration loads", () => {
    const html = renderHome(undefined);
    expect(html).not.toContain("Download on the App Store");
    expect(html).not.toContain("Coming soon");
    expect(html.match(/Checking…/g)).toHaveLength(2);
  });

  // Review of #239: at 320 px the App Store link took GitHub's place when the config loaded,
  // so a tap during loading could hit the wrong link.
  it("keeps GitHub first in the hero and on the card, so it never moves as the config loads", () => {
    for (const download of [undefined, null, APP_STORE] as const) {
      const html = renderHome(download);
      const links = [...html.matchAll(/<a\b[^>]*href="([^"]+)"/g)].map((m) => m[1]);
      const github = links.filter((href) => href === "https://github.com/esaueng/madegood");
      expect(github, String(download)).toHaveLength(2);
      if (download) {
        // Each App Store link comes right after a GitHub link.
        links.forEach((href, i) => {
          if (href === APP_STORE.url)
            expect(links[i - 1]).toBe("https://github.com/esaueng/madegood");
        });
      }
    }
  });

  it("renders the button only for a set link", () => {
    expect(renderToString(createElement(DownloadButton, { download: null }))).toBe("");
    expect(renderToString(createElement(DownloadButton, { download: undefined }))).toBe("");
    const beta = renderToString(
      createElement(DownloadButton, {
        download: { url: "https://testflight.apple.com/join/x", store: "testflight" },
      }),
    );
    expect(beta).toContain("Join the TestFlight beta");
    expect(
      downloadNote({ url: "https://testflight.apple.com/join/x", store: "testflight" }, "hero"),
    ).toContain("TestFlight");
  });
});

describe("landing page screenshots", () => {
  const files = Object.keys(import.meta.glob("../public/screenshots/*.webp")).map((f) =>
    f.replace("../public", ""),
  );

  it("describe every screenshot in its alt text, in both themes", () => {
    const html = renderHome(null);
    const all = alts(html);
    // The logo on the download card is decorative; every screenshot has a real description.
    const described = all.filter((alt) => alt !== "");
    expect(all.length - described.length).toBe(1);
    for (const shot of [HERO_PHONE, ...SEE_IT]) {
      expect(shot.alt.length, shot.name).toBeGreaterThan(30);
      // Review of #239: kilometers are for distance only.
      expect(shot.alt, shot.name).not.toMatch(
        /(heart rate|speeds?) in (kilomet(?:er|re)s|km(?!\/h))/,
      );
      // The light and the dark capture: whichever shows is read, never neither.
      expect(
        described.filter((alt) => alt === shot.alt),
        shot.name,
      ).toHaveLength(2);
    }
    expect(described).toContain(HERO_WATCH.alt);
    expect(new Set(described).size).toBe(SEE_IT.length + 2);
  });

  it("shows the light capture in light mode and the dark one in dark mode", () => {
    const html = renderToString(createElement(ThemedScreenshot, { shot: SEE_IT[0] as Screenshot }));
    expect(html).toMatch(
      /src="\/screenshots\/iphone-history-light.webp"[^>]*class="[^"]*dark:hidden/,
    );
    expect(html).toMatch(
      /src="\/screenshots\/iphone-history-dark.webp"[^>]*class="[^"]*hidden[^"]*dark:block/,
    );
    expect(html).toContain('loading="lazy"');
  });

  // Review of #239: both hero captures loaded eagerly at high priority.
  it("loads only the showing hero capture at once; the other theme's waits", () => {
    const html = renderToString(
      createElement(ThemedScreenshot, { shot: HERO_PHONE, priority: true }),
    );
    // Outside a browser the theme resolves to light (System, no dark media match).
    expect(html).toMatch(
      /src="[^"]*iphone-live-light.webp"[^>]*loading="eager"[^>]*fetchPriority="high"/,
    );
    expect(html).toMatch(
      /src="[^"]*iphone-live-dark.webp"[^>]*loading="lazy"[^>]*fetchPriority="low"/,
    );
    expect(html.match(/loading="eager"/g)).toHaveLength(1);
  });

  it("has a light and a dark file for every iPhone screenshot, and nothing unused", () => {
    const used = [
      HERO_WATCH.src,
      ...[HERO_PHONE, ...SEE_IT].flatMap((s) => [
        `/screenshots/${s.name}-light.webp`,
        `/screenshots/${s.name}-dark.webp`,
      ]),
    ];
    expect([...files].sort()).toEqual([...used].sort());
  });
});

describe("screenshot files", () => {
  // The files' bytes, as data URLs (Vite's `?inline`), since the tests run without a file system.
  const inline = import.meta.glob("../public/screenshots/*.webp", {
    query: "?inline",
    import: "default",
    eager: true,
  }) as Record<string, string>;

  /** The RIFF chunk IDs of a WebP file. */
  function chunks(bytes: Uint8Array): string[] {
    const ids: string[] = [];
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    for (let i = 12; i + 8 <= bytes.length; ) {
      ids.push(String.fromCharCode(...bytes.subarray(i, i + 4)));
      const size = view.getUint32(i + 4, true);
      i += 8 + size + (size & 1);
    }
    return ids;
  }

  // Review of #239: the captures carried an ICC profile; nothing but the image may ship.
  it("are small WebP images with no metadata (no ICC profile, EXIF or XMP)", () => {
    const entries = Object.entries(inline);
    expect(entries.length).toBe(11);
    for (const [path, url] of entries) {
      const bytes = Uint8Array.from(atob(url.slice(url.indexOf(",") + 1)), (c) => c.charCodeAt(0));
      expect(String.fromCharCode(...bytes.subarray(8, 12)), path).toBe("WEBP");
      expect(bytes.length, path).toBeLessThanOrEqual(25_000);
      expect(chunks(bytes), path).toEqual(["VP8 "]);
    }
  });
});

describe("resolved theme", () => {
  it("follows Light and Dark, and the system for System", () => {
    expect(resolveTheme("light", true)).toBe("light");
    expect(resolveTheme("dark", false)).toBe("dark");
    expect(resolveTheme("system", true)).toBe("dark");
    expect(resolveTheme("system", false)).toBe("light");
  });
});

describe("top bar on phones", () => {
  // Preview of #234: the logo link was 32 × 44 px and the Support icon link 42 × 44 px.
  it("gives the logo and nav links at least 44 × 44 px at every width", () => {
    for (const classes of [LOGO_LINK, NAV_LINK]) {
      const list = classes.split(/\s+/);
      expect(list).toContain("min-h-11");
      expect(list).toContain("min-w-11");
      // Nothing narrows them again at a breakpoint.
      expect(list.filter((c) => /min-w-|^w-|max-w-/.test(c) && c !== "min-w-11")).toEqual([]);
    }
    // The logo shows only its 32 px mark on phones; the target stays 44 px wide.
    expect(rootSource).toContain("className={LOGO_LINK}");
    expect(rootSource).toMatch(/const navLink = NAV_LINK;/);
  });
});
