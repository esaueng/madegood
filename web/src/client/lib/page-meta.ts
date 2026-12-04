/** index.html's title and description, which every page without its own goes back to. */
export const SITE_TITLE = "MadeGood";
export const SITE_DESCRIPTION =
  "Open-source tracking for sailing, paddling, and time on the water.";

export type PageMeta = { title: string; description: string };

/** Pages with their own title and description (WCAG 2.4.2: every page has a unique title). */
const PAGE_META: Record<string, PageMeta> = {
  "/": {
    title: "MadeGood: tracking for sailing, paddling and time on the water",
    description: SITE_DESCRIPTION,
  },
  "/support": {
    title: "Support · MadeGood",
    description:
      "Help with MadeGood on iPhone and Apple Watch: contact, syncing from the watch, accounts, data export and deletion, and permissions.",
  },
  "/privacy": {
    title: "Privacy policy · MadeGood",
    description:
      "What MadeGood's apps, website and servers collect, why, how long it is kept, and how to export or delete it.",
  },
  "/sessions": { title: "Your sessions · MadeGood", description: SITE_DESCRIPTION },
  "/settings": { title: "Settings · MadeGood", description: SITE_DESCRIPTION },
  "/signin": { title: "Sign in · MadeGood", description: SITE_DESCRIPTION },
};

const NOT_FOUND: PageMeta = { title: "Page not found · MadeGood", description: SITE_DESCRIPTION };

/**
 * The document title and description for a path, or null for the pages that set their own
 * (/s/:id and /u/:profileKey, whose titles come from the session or profile).
 */
export function pageMeta(pathname: string, notFound: boolean): PageMeta | null {
  if (notFound) return NOT_FOUND;
  if (pathname.startsWith("/s/") || pathname.startsWith("/u/")) return null;
  const path = pathname.length > 1 ? pathname.replace(/\/+$/, "") : pathname;
  return PAGE_META[path] ?? { title: SITE_TITLE, description: SITE_DESCRIPTION };
}
