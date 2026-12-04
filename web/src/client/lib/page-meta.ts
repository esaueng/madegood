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
  // Statistics is a view under Sessions (its route lands with the session list redesign).
  "/sessions/statistics": { title: "Statistics · MadeGood", description: SITE_DESCRIPTION },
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
  const path = normalize(pathname);
  if (path.startsWith("/s/") || path.startsWith("/u/")) return null;
  return PAGE_META[path] ?? { title: SITE_TITLE, description: SITE_DESCRIPTION };
}

/**
 * Route matching ignores case and trailing slashes, so the lookups do too. The router also
 * percent-encodes some characters in a match's pathname that the address keeps as typed
 * (`@` becomes `%40`), so both sides are decoded before comparing.
 */
const normalize = (pathname: string) =>
  (pathname.length > 1 ? decodeSegments(pathname.replace(/\/+$/, "")) : pathname).toLowerCase() ||
  "/";

/** Decodes each segment on its own, so an encoded slash (`%2F`) never becomes a separator. */
const decodeSegments = (pathname: string) =>
  pathname
    .split("/")
    .map((segment) => {
      try {
        return decodeURIComponent(segment).replaceAll("/", "%2F");
      } catch {
        return segment;
      }
    })
    .join("/");

/**
 * Whether the router is showing its not-found page: the deepest match covers less than the
 * whole path (`/settings/nope` keeps `/settings` as a partial match), or there is none.
 */
export function isNotFound(pathname: string, deepestMatchPathname: string | undefined): boolean {
  return (
    deepestMatchPathname === undefined || normalize(deepestMatchPathname) !== normalize(pathname)
  );
}
