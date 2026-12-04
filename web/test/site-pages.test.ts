import { createElement } from "react";
import { renderToString } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { AppleSignInButton } from "../src/client/components/apple-sign-in-button";
import { DownloadButton } from "../src/client/components/download-button";
import { pageMeta, SITE_DESCRIPTION } from "../src/client/lib/page-meta";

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
