import { createElement } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { AppleSignInButton } from "../src/client/components/apple-sign-in-button";
import { DownloadButton } from "../src/client/components/download-button";
import { isNotFound, pageMeta, SITE_DESCRIPTION } from "../src/client/lib/page-meta";
import { privacyZonesIntro } from "../src/client/lib/privacy-zones-copy";

describe("page titles", () => {
  it("gives every site page its own descriptive title (WCAG 2.4.2)", () => {
    const paths = ["/", "/support", "/privacy", "/sessions", "/settings", "/signin"];
    const titles = paths.map((path) => pageMeta(path, false)?.title);
    expect(new Set(titles).size).toBe(paths.length);
    for (const title of titles) {
      expect(title).toMatch(/MadeGood/);
      expect(title).not.toBe("MadeGood");
    }
    expect(pageMeta("/privacy", false)?.title).toBe("Privacy policy · MadeGood");
    expect(pageMeta("/sessions", false)?.title).toBe("Your sessions · MadeGood");
    expect(pageMeta("/settings/", false)?.title).toBe("Settings · MadeGood");
  });

  it("titles a page that doesn't exist as not found", () => {
    expect(pageMeta("/nope", true)).toEqual({
      title: "Page not found · MadeGood",
      description: SITE_DESCRIPTION,
    });
  });

  it("matches paths the way the router does: any case, trailing slash", () => {
    expect(pageMeta("/Settings", false)?.title).toBe("Settings · MadeGood");
    expect(pageMeta("/PRIVACY/", false)?.title).toBe("Privacy policy · MadeGood");
  });

  // Review of #225: /settings/nope kept /settings as a partial match and was titled "MadeGood".
  it("treats a partial match as not found", () => {
    expect(isNotFound("/settings/nope", "/settings")).toBe(true);
    expect(isNotFound("/s/abc/nope", "/s/abc")).toBe(true);
    expect(isNotFound("/nope", "/")).toBe(true);
    expect(isNotFound("/nope", undefined)).toBe(true);
    expect(isNotFound("/settings", "/settings")).toBe(false);
    expect(isNotFound("/Settings/", "/settings")).toBe(false);
    expect(isNotFound("/s/abc", "/s/abc")).toBe(false);
    expect(isNotFound("/", "/")).toBe(false);
  });

  // Re-check of #225: the router keeps "@" in the address but encodes it in the match, so a
  // profile link was titled "Page not found".
  it("compares encoded and literal characters as the same path", () => {
    expect(isNotFound("/u/@skipper~abc", "/u/%40skipper~abc")).toBe(false);
    expect(isNotFound("/u/%40skipper~abc", "/u/@skipper~abc")).toBe(false);
    expect(isNotFound("/u/%E0%A4%A", "/u/%E0%A4%A")).toBe(false);
    expect(isNotFound("/u/@skipper~abc/nope", "/u/%40skipper~abc")).toBe(true);
    // An encoded slash is part of a segment, not a separator to trim.
    expect(isNotFound("/settings/%2F", "/settings")).toBe(true);
    expect(isNotFound("/settings/%2f/", "/settings")).toBe(true);
  });

  it("leaves session and profile pages to set their own title", () => {
    expect(pageMeta("/s/abc", false)).toBeNull();
    expect(pageMeta("/u/abc", false)).toBeNull();
  });
});

describe("landing page download", () => {
  it("shows a plain notice, not a button or TestFlight, until DOWNLOAD_URL is set", () => {
    const html = renderToString(createElement(DownloadButton, { download: null }));
    expect(html).toContain("Coming soon to the App Store");
    expect(html).not.toContain("TestFlight");
    expect(html).not.toMatch(/<a|<button|border-dashed/);
    expect(html).toMatch(/^<p/);
  });

  it("links to the App Store once it is set", () => {
    const html = renderToString(
      createElement(DownloadButton, {
        download: { url: "https://apps.apple.com/app/id1", store: "app-store" },
      }),
    );
    expect(html).toContain('href="https://apps.apple.com/app/id1"');
    expect(html).toContain("Download on the App Store");
  });
});

describe("Sign in with Apple button", () => {
  it("uses Apple's title and black or white only, and starts web sign-in", () => {
    const html = renderToString(createElement(AppleSignInButton, { next: "/settings" }));
    expect(html).toContain(">Sign in with Apple</a>");
    expect(html).toContain('href="/api/auth/web/apple?next=%2Fsettings"');
    expect(html).toContain("bg-black text-white");
    expect(html).toContain("dark:bg-white dark:text-black");
    expect(html).not.toContain("bg-primary");
  });
});

// Review of #225: while /api/config is loading or failed, the copy must not claim sessions are
// private, which is false on a server with sharing on.
describe("privacy zones copy", () => {
  it("says who sees the cut-out track only when sharing is on", () => {
    expect(privacyZonesIntro(true)).toMatch(/shared or public session/);
    // Off: zones apply once sharing is available; nothing claims anyone else can see a session.
    expect(privacyZonesIntro(false)).toMatch(/once sharing is available/);
    expect(privacyZonesIntro(false)).not.toMatch(/anyone|public/i);
    expect(privacyZonesIntro(false)).toMatch(/You always see your whole track/);
  });

  it("makes no claim about who can see sessions until the setting is known", () => {
    const text = privacyZonesIntro(undefined);
    expect(text).not.toMatch(/shar|only you|private:/i);
    expect(text).toMatch(/Click or tap the map/);
  });
});
