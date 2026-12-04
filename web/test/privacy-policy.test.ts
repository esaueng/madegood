import { isValidElement, type ReactNode } from "react";
import { describe, expect, it } from "vitest";
import {
  POLICY_LAST_UPDATED,
  POLICY_SECTIONS,
  PrivacyPolicy,
} from "../src/client/components/privacy-policy";

/**
 * The policy's text, read from its React element tree rather than from rendered HTML, so
 * phrases match across tags and line breaks without parsing markup. Function components
 * (the page's sections) are called; anything else (elements, Link) contributes its children.
 */
function textOf(node: ReactNode): string {
  if (node === null || node === undefined || typeof node === "boolean") return "";
  if (typeof node === "string" || typeof node === "number") return String(node);
  if (Array.isArray(node)) return node.map(textOf).join("");
  if (isValidElement<{ children?: ReactNode }>(node)) {
    const { type, props } = node;
    if (typeof type === "function") {
      return textOf((type as (p: typeof props) => ReactNode)(props));
    }
    return textOf(props.children);
  }
  return "";
}

/** The policy as text, on a server where sharing is off (the default deployment). */
async function renderPolicy() {
  return textOf(PrivacyPolicy({ sharing: false })).replace(/\s+/g, " ");
}

/** The link targets in the policy, for checking where its history links point. */
function hrefsOf(node: ReactNode): string[] {
  if (Array.isArray(node)) return node.flatMap(hrefsOf);
  if (!isValidElement<{ children?: ReactNode; href?: string }>(node)) return [];
  const { type, props } = node;
  if (typeof type === "function") return hrefsOf((type as (p: typeof props) => ReactNode)(props));
  return [...(props.href ? [props.href] : []), ...hrefsOf(props.children)];
}

// Review of #133 at 6250414: the policy must match what the service does.
describe("/privacy", () => {
  it("says sharing is unavailable for now and what happened to shared sessions", async () => {
    const text = await renderPolicy();
    expect(text).toContain("Sharing is unavailable for now. Every session is private");
    expect(text).toContain(
      "every unlisted or public session became private and every public profile was turned off",
    );
  });

  it("says Cloudflare keeps sampled request records with the IP for up to 31 days", async () => {
    const text = await renderPolicy();
    expect(text).toContain("Cloudflare processes your IP address");
    expect(text).toMatch(/keeps a sample of those requests, including the IP address.*31 days/);
    expect(text).toContain("Cloudflare's documentation");
  });

  it("discloses the opt-in profile's public display name, URL and API", async () => {
    const text = await renderPolicy();
    expect(text).toContain("Profiles start off");
    expect(text).toContain("The link uses a random ID by default");
    expect(text).toContain(
      "the enabled profile's display name and public session data from the public profile API",
    );
  });

  it("discloses profile identity on public session pages and in their API responses", async () => {
    const text = await renderPolicy();
    expect(text).toContain("public session API (/api/sessions/ and the session ID)");
    expect(text).toContain("link to an enabled profile and show its chosen name if present");
    expect(text).toContain(
      "Private and unlisted sessions omit the profile, as do all session link previews.",
    );
  });

  it("describes website privacy zones apart from iPhone sync", async () => {
    expect(await renderPolicy()).toContain(
      "whether or not Sync sessions is on and even if you never use the iPhone app",
    );
  });

  it("says anchor setup uses location before arming and the backup fires on unusable fixes", async () => {
    const text = await renderPolicy();
    expect(text).toContain("Opening the Anchor Alarm screen starts location");
    expect(text).toContain("before you arm anything");
    expect(text).toContain("usable GPS positions stop arriving");
    expect(text).not.toContain("GPS stops updating");
  });

  it("describes all weather as Apple WeatherKit and never names another weather service", async () => {
    const text = await renderPolicy();
    expect(text).not.toMatch(/open-?meteo/i);
    expect(text).not.toContain("90 days");
    expect(text).toContain("asks Apple Weather (WeatherKit) for the hourly wind");
    expect(text).toContain("Apple never sees your IP address or the viewer's for it");
    // WeatherKit allows only temporary caching: wind is fetched on view, never stored.
    expect(text).toContain("When someone views an unlisted or public session");
    expect(text).toContain("for up to 3 hours, in Cloudflare's cache");
    expect(text).toContain("data exports do not include it");
    expect(text).not.toMatch(/stored with the session\. Apple/);
    expect(text).not.toContain("and the wind (below)");
  });

  // Review of #133 at 547913b.
  it("says sign-in reaches the server before an account exists and what it stores", async () => {
    const text = await renderPolicy();
    expect(text).toContain("The apps send nothing to MadeGood until you try to sign in");
    expect(text).not.toContain("Without an account, nothing reaches MadeGood");
    expect(text).toContain("sends MadeGood's server, through Cloudflare");
    expect(text).toContain("before any account exists, and also when signing in then fails");
    expect(text).toContain("stores the following even if you never turn on sync");
    expect(text).toContain("storing a hash of its refresh token");
    expect(text).toContain("Visibility of new sessions, which starts at Private");
  });

  // Review of #133 at 58ed722: the account record is written before tokens are issued.
  it("says a sign-in failing after account creation can leave the account record", async () => {
    const text = await renderPolicy();
    expect(text).not.toMatch(
      /If the sign-in fails, MadeGood stores nothing|failed sign-in stores nothing/,
    );
    expect(text).toContain("the confirmation is not valid or there were too many attempts");
    // Review of #133 at 6d1f5b0: a refused sign-in for an account being deleted can still
    // retry the deletion and record the next retry time.
    expect(text).not.toContain("or the account is still being deleted), MadeGood stores nothing");
    expect(text).toContain("may retry finishing the deletion and note when to try again");
    expect(text).toContain("can still leave the account record");
    expect(text).toContain("MadeGood does not remove such a record on its own");
  });

  it("does not say the iPhone shows or checks Visibility of new sessions", async () => {
    const text = await renderPolicy();
    expect(text).not.toContain("The iPhone checks that setting");
    expect(text).not.toMatch(/last checked/i);
  });

  it("describes the iPhone weather cache as merged in #141", async () => {
    const text = await renderPolicy();
    expect(text).toContain("refresh automatically every 15 minutes");
    expect(text).toContain("turning them on or refreshing by hand fetches them at once");
    expect(text).toContain(
      "reuses current conditions for up to 15 minutes, forecast wind for up to 1 hour and past wind for up to 24 hours",
    );
    // Reuse periods, not retention: expired entries wait for cleanup or iOS (review at 58ed722).
    expect(text).toContain("stays in the cache until the app's cleanup removes it");
    expect(text).toContain("when the app starts and each time it returns to the foreground");
    expect(text).toContain("updating the app removes them");
    expect(text).not.toContain("at most every 15 minutes");
  });

  it("promises automatic deletion retries without an interval the code can't keep", async () => {
    const text = await renderPolicy();
    expect(text).toContain("tries again automatically, waiting longer after each failure");
    expect(text).not.toMatch(/every 6 hours|six hours/);
    // 20 minutes is the minimum grace period, not a completion time (review at 58ed722).
    expect(text).not.toContain("About 20 minutes after your request");
    expect(text).toContain("no sooner than 20 minutes after your request");
    expect(text).toContain("only once that cleanup has succeeded");
    expect(text).toContain("every sign-in ends and the account is locked");
  });

  it("links the history of both the old route file and the component", () => {
    const hrefs = hrefsOf(PrivacyPolicy());
    expect(hrefs).toContain(
      "https://github.com/esaueng/madegood/commits/main/web/src/client/components/privacy-policy.tsx",
    );
    expect(hrefs).toContain(
      "https://github.com/esaueng/madegood/commits/main/web/src/client/routes/privacy.tsx",
    );
  });
});

type Props = { children?: ReactNode; id?: string; title?: string; href?: string };

/** Every element in the policy's tree, without calling function components (so sections stay). */
function elementsOf(node: ReactNode): { type: unknown; props: Props }[] {
  if (Array.isArray(node)) return node.flatMap(elementsOf);
  if (!isValidElement<Props>(node)) return [];
  const { props } = node;
  // The Sharing details are a component of their own; expand it to see what it renders.
  if (typeof node.type === "function" && node.type.name === "SharingDetails") {
    return elementsOf((node.type as (p: Props) => ReactNode)(props));
  }
  const own = [{ type: node.type, props }];
  const { children, ...rest } = props;
  const nested = [children, ...Object.values(rest).filter((v) => isValidElement(v))];
  return [...own, ...nested.flatMap(elementsOf)];
}

describe("/privacy layout", () => {
  const tree = PrivacyPolicy({ sharing: false });
  const all = elementsOf(tree);
  const sections = all
    .filter((e) => typeof e.type === "function" && e.type.name === "Section")
    .map((e) => ({ id: e.props.id, title: e.props.title }));

  it("lists every section, in page order, under On this page", () => {
    expect(sections).toEqual([...POLICY_SECTIONS]);
    const tocLinks = all.filter((e) => e.type === "a" && e.props.href?.startsWith("#"));
    expect(tocLinks.map((e) => e.props.href)).toEqual(POLICY_SECTIONS.map((s) => `#${s.id}`));
  });

  it("says when it was last updated, or where its history is until the date is set", () => {
    const text = textOf(tree).replace(/\s+/g, " ");
    if (POLICY_LAST_UPDATED) expect(text).toContain(`Last updated: ${POLICY_LAST_UPDATED}`);
    else expect(text).toContain("Last updated: see the history of this policy");
  });

  it("folds how sharing works into a details element while sharing is off", () => {
    const details = all.filter((e) => e.type === "details");
    expect(details).toHaveLength(1);
    const folded = textOf(details[0]?.props.children).replace(/\s+/g, " ");
    expect(folded).toContain("How sharing works when it is available");
    expect(folded).toContain("Visibility of new sessions");
    expect(folded).toContain("Turning sharing off.");
    // The notice that sharing is off stays visible above it.
    expect(folded).not.toContain("Sharing is unavailable for now.");
  });

  // Review of #239: on a server with SHARING=on the disclosure stayed collapsed, hiding what
  // unlisted and public sessions expose.
  it("shows how sharing works in full, unfolded, when sharing is on", () => {
    const shared = PrivacyPolicy({ sharing: true });
    const elements = elementsOf(shared);
    expect(elements.filter((e) => e.type === "details" || e.type === "summary")).toEqual([]);
    const text = textOf(shared).replace(/\s+/g, " ");
    expect(text).toContain("Visibility of new sessions");
    expect(text).toContain("Turning sharing off.");
    expect(text).not.toContain("How sharing works when it is available");
  });
});

// Review of #239: the notice said "unavailable" while the configuration was still loading, and
// whatever the server's setting, it must agree with the fold below it.
describe("/privacy sharing notice", () => {
  const OFF_NOTICE = "Sharing is unavailable for now. Every session is private";
  const NEUTRAL_NOTICE =
    "Whether sessions can be shared depends on how this server is set up. This section describes how sharing works when it is available.";
  const stateOf = (sharing: boolean | undefined) => {
    const tree = PrivacyPolicy({ sharing });
    return {
      text: textOf(tree).replace(/\s+/g, " "),
      folded: elementsOf(tree).some((e) => e.type === "details"),
    };
  };

  it("makes no claim either way while the configuration loads, and keeps the details folded", () => {
    // Undefined is what routes/privacy.tsx passes until GET /api/config answers.
    for (const tree of [PrivacyPolicy({ sharing: undefined }), PrivacyPolicy()]) {
      const text = textOf(tree).replace(/\s+/g, " ");
      const folded = elementsOf(tree).some((e) => e.type === "details");
      expect(text).toContain(NEUTRAL_NOTICE);
      expect(text).not.toContain("unavailable");
      expect(text).not.toContain("switched off");
      expect(folded).toBe(true);
    }
  });

  it("says sharing is unavailable, and folds the details, when it is off", () => {
    const { text, folded } = stateOf(false);
    expect(text).toContain(OFF_NOTICE);
    expect(text).toContain(
      "The rest of this section describes how sharing works when it is available.",
    );
    expect(text).not.toContain(NEUTRAL_NOTICE);
    expect(folded).toBe(true);
  });

  it("drops both notices, and unfolds the details, when it is on", () => {
    const { text, folded } = stateOf(true);
    expect(text).not.toContain("unavailable");
    expect(text).not.toContain(NEUTRAL_NOTICE);
    expect(text).not.toContain("describes how sharing works when it is available");
    expect(text).toContain("Visibility of new sessions");
    expect(folded).toBe(false);
  });
});
