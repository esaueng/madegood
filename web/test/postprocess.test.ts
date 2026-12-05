import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { eq, inArray } from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { describe, expect, it, vi } from "vitest";
import { createApp } from "../src/server/app";
import { sessions, users } from "../src/server/db/schema";
import {
  Claimed,
  enqueuePostprocess,
  handlePostprocessBatch,
  POSTPROCESS_CLAIM_MS,
  PREVIEW_BACKFILL_INLINE,
  PREVIEW_REQUEST_COOLDOWN_MS,
  parsePreviewRecord,
  processInline,
  processMessage,
  processSession,
  queuePreviewBackfill,
  refreshUserInline,
  retryDelaySeconds,
  type SessionMessage,
  sweepPendingZoneChanges,
  USER_PAGE,
} from "../src/server/lib/postprocess";
import { selectReadableSessions } from "../src/server/lib/readable-sessions";
import {
  decodePolyline,
  ROUTE_PREVIEW_VERSION,
  type RoutePreview,
} from "../src/server/lib/route-preview";
import { insideZone, SHARED_TRACK_MAX_FIXES } from "../src/server/lib/session-privacy";
import { storeTrack } from "../src/server/lib/session-upload";
import { userPrefix } from "../src/server/lib/storage";
import { TrackTooLarge, trackKey } from "../src/server/lib/track";
import {
  boundsCenter,
  deriveTrack,
  geohash,
  InvalidTrack,
  lonRange,
} from "../src/server/lib/track-derived";
import { api, bearer, type SignIn, signIn, weatherKitRequests } from "./apple";

// Synthetic data only (AGENTS.md): positions near 0,0 and dates in 2022.
const START = "2022-01-01T10:00:00.000Z";
const START_MS = Date.parse(START);
/** About 111 m of latitude per 0.001°. */
const DEG_PER_M = 1 / 111_195;

type Fix = [t: number, lat: number, lon: number];

/** A track v1 document with the given fixes, keys sorted as WaterKit writes them. */
const track = (id: string, fixes: Fix[]) => ({
  analyzerVersion: "1.0.0",
  events: [],
  gps: {
    t: fixes.map((f) => f[0]),
    lat: fixes.map((f) => f[1]),
    lon: fixes.map((f) => f[2]),
    spd: fixes.map(() => 2),
    crs: fixes.map(() => 0),
    hacc: fixes.map(() => 4),
  },
  hr: { t: [], bpm: [] },
  sessionId: id,
  sport: "kayak",
  startedAt: START,
  summary: {},
  v: 1,
});

/** A northbound line from 0,0: one fix every 10 s, 10 m apart, for `count` fixes. */
const line = (count: number): Fix[] =>
  Array.from({ length: count }, (_, i) => [i * 10, Number((i * 10 * DEG_PER_M).toFixed(7)), 0]);

async function gzip(text: string) {
  const stream = new Blob([text]).stream().pipeThrough(new CompressionStream("gzip"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

const json = (method: string, body: unknown, token: string) => ({
  method,
  headers: { ...bearer(token), "content-type": "application/json" },
  body: JSON.stringify(body),
});

const metadata = { sport: "kayak", startedAt: START, endedAt: "2022-01-01T11:00:00.000Z" };

async function upload(owner: SignIn, id: string, body: unknown, revision = 0) {
  const query = revision > 0 ? `?revision=${revision}` : "";
  const put = await api(`/sessions/${id}${query}`, json("PUT", metadata, owner.accessToken));
  expect([200, 201]).toContain(put.status);
  const response = await api(`/sessions/${id}/track${query}`, {
    method: "PUT",
    headers: { ...bearer(owner.accessToken), "content-type": "application/gzip" },
    body: await gzip(JSON.stringify(body)),
  });
  expect(response.status).toBe(204);
  return response;
}

const row = async (id: string) => {
  const [found] = await drizzle(env.DB).select().from(sessions).where(eq(sessions.id, id));
  if (!found) throw new Error("no row");
  return found;
};

/** The message the upload of `id` queued, rebuilt from the row. */
async function messageFor(id: string): Promise<SessionMessage> {
  const r = await row(id);
  return {
    v: 1,
    sessionId: id,
    userId: r.userId,
    revision: r.uploadRevision,
    etag: r.trackEtag ?? "",
  };
}

async function getSession(token: string | null, id: string) {
  const response = await api(`/sessions/${id}`, { headers: token ? bearer(token) : {} });
  expect(response.status).toBe(200);
  return (await response.json()) as Record<string, unknown>;
}

/** Waits for the real queue consumer (wrangler.jsonc) to finish with the session. */
async function waitUntilProcessed(
  token: string | null,
  id: string,
  check = (s: Record<string, unknown>) => s.processing === "done",
) {
  const deadline = Date.now() + 20_000;
  for (;;) {
    const session = await getSession(token, id);
    if (check(session)) return session;
    if (Date.now() > deadline) throw new Error(`not processed: ${JSON.stringify(session)}`);
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
}

describe("derived track data", () => {
  it("finds the smallest longitude range, across the antimeridian too", () => {
    expect(lonRange(Float64Array.from([10, -5, 3]))).toEqual({ west: -5, east: 10 });
    expect(lonRange(Float64Array.from([179.5, -179.5, 179.9]))).toEqual({
      west: 179.5,
      east: -179.5,
    });
    expect(lonRange(new Float64Array())).toBeNull();
    expect(boundsCenter({ south: 0, north: 2, west: 179, east: -179 })).toEqual({
      lat: 1,
      lon: 180,
    });
    expect(boundsCenter({ south: 0, north: 2, west: 178, east: -176 })).toEqual({
      lat: 1,
      lon: -179,
    });
  });

  it("encodes geohashes", () => {
    expect(geohash(57.64911, 10.40744, 11)).toBe("u4pruydqqvj");
    expect(geohash(0.0001, 0.0001, 5)).toBe("s0000");
  });

  it("cuts zones and fixes beyond the map out of the public bounds only", () => {
    const id = crypto.randomUUID();
    const fixes: Fix[] = [...line(100), [995, 86, 0], [996, Number.NaN, 0], [997, 0, 200]];
    // A zone around the first 300 m of the line.
    const zone = { lat: 0, lon: 0, radiusM: 300 };
    const derived = deriveTrack(track(id.toUpperCase(), fixes), id, [zone]);
    expect(derived.bounds).toEqual({ south: 0, north: 86, west: 0, east: 0 });
    expect(derived.publicBounds?.south).toBeGreaterThan(300 * DEG_PER_M);
    expect(derived.publicBounds?.north).toBeCloseTo(990 * DEG_PER_M, 7);
    expect(derived.startGeohash).toBe("s0000");
    expect(derived.startedAt).toBe(START_MS);
    expect(derived.endedAt).toBe(START_MS + 995_000);
    // Everything hidden: no public bounds at all.
    expect(deriveTrack(track(id, line(5)), id, [zone]).publicBounds).toBeNull();
  });

  it("derives owner and public locations from accepted replay fixes", () => {
    const id = crypto.randomUUID();
    const input = track(id, [
      [0, 40, 30],
      [1, 0, 0],
      [2, 0, 0.001],
    ]);
    const projected = { ...input, gps: { ...input.gps, replaySegment: [null, 0, 0] } };
    const derived = deriveTrack(projected, id, []);
    expect(derived.bounds).toEqual({ south: 0, north: 0, west: 0, east: 0.001 });
    expect(derived.publicBounds).toEqual(derived.bounds);
    expect(derived.startGeohash).toBe("s0000");
    expect(derived.startedAt).toBe(START_MS + 1000);
    expect(derived.publicStartedAt).toBe(derived.startedAt);
  });

  it("rejects other documents and tracks over the shared fix cap", () => {
    const id = crypto.randomUUID();
    expect(() => deriveTrack(track(crypto.randomUUID(), line(2)), id, [])).toThrow(InvalidTrack);
    expect(() => deriveTrack({ ...track(id, line(2)), v: 2 }, id, [])).toThrow(InvalidTrack);
    const huge = track(id, []);
    huge.gps.t = new Array(SHARED_TRACK_MAX_FIXES + 1).fill(0);
    expect(() => deriveTrack(huge, id, [])).toThrow(TrackTooLarge);
  });
});

describe("upload post-processing", { timeout: 30_000 }, () => {
  it("is queued by a track upload and derives the bounds and times", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    // Cleared by the upload, until the consumer has run.
    const session = await waitUntilProcessed(owner.accessToken, id);
    expect(session).toMatchObject({
      processing: "done",
      bounds: { south: 0, west: 0, east: 0 },
      trackStartedAt: START,
      trackEndedAt: "2022-01-01T10:16:30.000Z",
      wind: null,
    });
    expect((await row(id)).startGeohash).toBe("s0000");
  });

  it("does not ask Apple during shared uploads or when sharing", async () => {
    const owner = await signIn();
    await drizzle(env.DB)
      .update(users)
      .set({ defaultVisibility: "unlisted" })
      .where(eq(users.id, owner.user.id));
    const id = crypto.randomUUID();
    const before = weatherKitRequests.length;
    await upload(owner, id, track(id, line(10)));
    const result = await processSession(env, await messageFor(id));
    expect(["processed", "skipped_done"]).toContain(result);
    expect(
      await (
        await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken))
      ).json(),
    ).toMatchObject({ processing: "done", wind: null });
    expect(weatherKitRequests).toHaveLength(before);
  });

  it("gives others only the bounds of what the shared track shows, and fetches wind", async () => {
    const owner = await signIn();
    const zone = await api(
      "/me/privacy-zones",
      json("POST", { lat: 0, lon: 0, radiusM: 300 }, owner.accessToken),
    );
    expect(zone.status).toBe(201);
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    const patch = await api(
      `/sessions/${id}`,
      json("PATCH", { visibility: "public" }, owner.accessToken),
    );
    expect(patch.status).toBe(200);

    const mine = await waitUntilProcessed(owner.accessToken, id);
    expect((mine.bounds as { south: number }).south).toBe(0);
    const theirs = await getSession(null, id);
    expect((theirs.bounds as { south: number }).south).toBeGreaterThan(300 * DEG_PER_M);
    expect(theirs.wind).toMatchObject({
      source: "weatherkit",
      directionDeg: 270,
      speedMps: 5,
    });
  });

  it("drops duplicates, stale revisions, replaced tracks and deleted sessions", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)), 1);
    const first = await messageFor(id);
    await waitUntilProcessed(owner.accessToken, id);
    expect(await processSession(env, first)).toBe("skipped_done");

    // A newer revision clears the derived data at once, before its own track arrives.
    const put = await api(`/sessions/${id}?revision=2`, json("PUT", metadata, owner.accessToken));
    expect(put.status).toBe(200);
    expect(await getSession(owner.accessToken, id)).toMatchObject({
      processing: "none",
      bounds: null,
      trackStartedAt: null,
    });
    expect((await row(id)).minLat).toBeNull();
    expect(await processSession(env, first)).toBe("skipped_stale");

    await upload(owner, id, track(id, line(20)), 2);
    const second = await messageFor(id);
    expect(second.etag).not.toBe(first.etag);
    expect(await processSession(env, { ...second, etag: first.etag })).toBe("skipped_stale");

    expect(
      (await api(`/sessions/${id}`, { method: "DELETE", headers: bearer(owner.accessToken) }))
        .status,
    ).toBe(204);
    expect(await processSession(env, second)).toBe("skipped_stale");
    expect(await processSession(env, { nonsense: true })).toBe("invalid_message");
  });

  it("marks tracks that are not this session's, and keeps their derived data empty", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(crypto.randomUUID(), line(10)));
    const session = await waitUntilProcessed(
      owner.accessToken,
      id,
      (s) => s.processing !== "pending",
    );
    expect(session).toMatchObject({ processing: "invalid", bounds: null });
  });

  it("clears and recomputes public bounds when a privacy zone is added", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "unlisted" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id);
    expect(((await getSession(null, id)).bounds as { south: number }).south).toBe(0);

    const zone = await api(
      "/me/privacy-zones",
      json("POST", { lat: 0, lon: 0, radiusM: 300 }, owner.accessToken),
    );
    expect(zone.status).toBe(201);
    // Cleared in the same request, so the old box is never served with the new zone.
    const r = await row(id);
    expect([r.publicMinLat, r.publicZonesVersion]).toEqual([null, null]);
    expect((await getSession(null, id)).bounds).toBeNull();

    const theirs = await waitUntilProcessed(null, id, (s) => s.bounds !== null);
    expect((theirs.bounds as { south: number }).south).toBeGreaterThan(300 * DEG_PER_M);
  });

  it("acks finished messages and retries failed track processing with backoff", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)));
    await waitUntilProcessed(owner.accessToken, id);
    const message = await messageFor(id);
    const ack = vi.fn();
    const retry = vi.fn();
    const batch = {
      messages: [{ id: "retry", attempts: 3, body: message, ack, retry }],
    } as unknown as MessageBatch<unknown>;
    const brokenTracks = {
      get: async () => {
        throw new Error("R2 unavailable");
      },
    } as unknown as R2Bucket;
    await handlePostprocessBatch(batch, env);
    expect(ack).toHaveBeenCalledOnce();
    expect(retry).not.toHaveBeenCalled();

    await drizzle(env.DB).update(sessions).set({ processedEtag: null }).where(eq(sessions.id, id));
    await handlePostprocessBatch(batch, { ...env, TRACKS: brokenTracks });
    expect(retry).toHaveBeenCalledExactlyOnceWith({ delaySeconds: 120 });
    expect([1, 2, 5, 10].map(retryDelaySeconds)).toEqual([30, 60, 480, 3600]);
  });

  it("processes after the response when there is no queue binding", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)));
    await waitUntilProcessed(owner.accessToken, id);
    const message = await messageFor(id);
    await drizzle(env.DB).update(sessions).set({ processedEtag: null }).where(eq(sessions.id, id));
    const ctx = createExecutionContext();
    await enqueuePostprocess({ DB: env.DB, TRACKS: env.TRACKS }, ctx, [message]);
    await waitOnExecutionContext(ctx);
    expect((await row(id)).processedEtag).toBe(message.etag);
  });
});

describe("review of #72", { timeout: 30_000 }, () => {
  const addZone = (token: string) =>
    api("/me/privacy-zones", json("POST", { lat: 0, lon: 0, radiusM: 300 }, token));
  const zonesMarker = async (userId: string) => {
    const [marker] = await drizzle(env.DB)
      .select({ version: users.zonesVersion, queued: users.zonesQueuedVersion })
      .from(users)
      .where(eq(users.id, userId));
    if (!marker) throw new Error("no user");
    return marker;
  };
  const south = (s: Record<string, unknown>) => (s.bounds as { south: number } | null)?.south;

  it("never stores a public box cut without a zone added while the track was being read", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id);
    const message = await messageFor(id);
    // Force a recompute, and add a zone between deriving (without it) and writing.
    await drizzle(env.DB).update(sessions).set({ processedEtag: null }).where(eq(sessions.id, id));
    let added = false;
    const outcome = await processSession(env, message, {
      hooks: {
        afterDerive: async () => {
          if (added) return;
          added = true;
          expect((await addZone(owner.accessToken)).status).toBe(201);
        },
      },
    });
    expect(outcome).toBe("processed");
    const r = await row(id);
    const [{ version } = { version: -1 }] = await drizzle(env.DB)
      .select({ version: users.zonesVersion })
      .from(users)
      .where(eq(users.id, owner.user.id));
    // The stale write was refused; the second pass used the zone.
    expect(r.publicZonesVersion).toBe(version);
    expect(r.publicMinLat).toBeGreaterThan(300 * DEG_PER_M);
    expect(south(await getSession(null, id))).toBeGreaterThan(300 * DEG_PER_M);
  });

  it("serves no public data computed at an older zones version, and recomputes it", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id);
    const before = await row(id);
    // A zone change the row has not caught up with (as if its requeue were still pending).
    await drizzle(env.DB)
      .update(users)
      .set({ zonesVersion: (before.publicZonesVersion ?? 0) + 1 })
      .where(eq(users.id, owner.user.id));
    const theirs = await getSession(null, id);
    expect([theirs.bounds, theirs.trackStartedAt]).toEqual([null, null]);
    expect(south(await getSession(owner.accessToken, id))).toBe(0);
    // processedEtag still matches, yet the message recomputes instead of skipping.
    expect(await processSession(env, await messageFor(id))).toBe("processed");
    expect(south(await getSession(null, id))).toBe(0);
  });

  it("gives others only the times of fixes outside the zones", async () => {
    const owner = await signIn();
    expect((await addZone(owner.accessToken)).status).toBe(201);
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "unlisted" }, owner.accessToken));
    const mine = await waitUntilProcessed(owner.accessToken, id);
    expect(mine.trackStartedAt).toBe(START);
    const theirs = await getSession(null, id);
    // 10 m a fix: the first fix outside 300 m is the 31st, 300 s in.
    expect(Date.parse(theirs.trackStartedAt as string)).toBeGreaterThanOrEqual(START_MS + 300_000);
    expect(theirs.trackEndedAt).toBe(mine.trackEndedAt);
  });

  it("ends a same-revision upload race at the last upload to attach, each with its own object", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)));
    const db = drizzle(env.DB);
    const original = (await row(id)).trackKey as string;
    const bytes = async (n: number) => gzip(JSON.stringify(track(id, line(n))));
    const keyA = trackKey(userPrefix(owner.user.id), id, 0);
    const keyB = trackKey(userPrefix(owner.user.id), id, 0);
    const input = { id, userId: owner.user.id, revision: 0 };
    const [a, b] = [await bytes(20), await bytes(30)];
    // A puts, then B puts and attaches, then A attaches: no upload overwrites another's bytes.
    let second: Awaited<ReturnType<typeof storeTrack>> | undefined;
    const first = await storeTrack(
      db,
      env.TRACKS,
      { ...input, key: keyA, bytes: a },
      {
        afterPut: async () => {
          second = await storeTrack(db, env.TRACKS, { ...input, key: keyB, bytes: b });
        },
      },
    );
    expect(second).toMatchObject({ kind: "attached", replaced: false });
    expect(first).toMatchObject({ kind: "attached", replaced: false });
    // A attached last, so the row names A's object; B's and the original were replaced and
    // deleted at once.
    const headA = await env.TRACKS.head(keyA);
    expect((await row(id)).trackKey).toBe(keyA);
    expect((await row(id)).trackEtag).toBe(headA?.etag);
    expect(await env.TRACKS.head(keyB)).toBeNull();
    expect(await env.TRACKS.head(original)).toBeNull();
    const message = await messageFor(id);
    expect(await processSession(env, message)).toBe("processed");
    expect((await row(id)).trackEndedAt).toBe(START_MS + 190_000);
  });

  it("fans a zone change out through one user message, page by page", async () => {
    const owner = await signIn();
    const db = drizzle(env.DB);
    const ids = Array.from({ length: USER_PAGE + 1 }, () => crypto.randomUUID()).sort();
    const rows = ids.map((id) => ({
      id,
      userId: owner.user.id,
      sport: "kayak" as const,
      startedAt: START_MS,
      trackKey: `users/${owner.user.id}/sessions/${id}/track.v1.gz`,
      trackEtag: "e",
    }));
    for (let i = 0; i < rows.length; i += 5) await db.insert(sessions).values(rows.slice(i, i + 5));
    const sent: unknown[] = [];
    const queue = {
      send: async (body: unknown) => void sent.push(body),
      sendBatch: async (batch: { body: unknown }[]) => void sent.push(...batch.map((m) => m.body)),
    } as unknown as Queue<never>;
    const queued = { DB: env.DB, TRACKS: env.TRACKS, POSTPROCESS: queue };
    const user = { v: 1, kind: "user", userId: owner.user.id };
    expect(await processMessage(queued, user)).toBe("user_requeued");
    expect(sent).toHaveLength(USER_PAGE + 1);
    expect(sent.at(-1)).toEqual({ ...user, after: ids[USER_PAGE - 1] });
    sent.length = 0;
    await processMessage(queued, { ...user, after: ids[USER_PAGE - 1] });
    expect(sent).toEqual([expect.objectContaining({ sessionId: ids[USER_PAGE] })]);
    // A failed send retries the user message instead of losing the rest.
    const failing = {
      ...queued,
      POSTPROCESS: {
        sendBatch: async () => Promise.reject(new Error("down")),
      } as unknown as Queue<never>,
    };
    await expect(processMessage(failing, user)).rejects.toThrow("down");
  });

  it("refuses a zone change it cannot queue, and leaves no zone behind", async () => {
    const owner = await signIn();
    const app = createApp();
    const failing = {
      send: async () => Promise.reject(new Error("down")),
      sendBatch: async () => Promise.reject(new Error("down")),
    };
    // A plain object: assigning onto `env` itself would change the binding for other tests.
    const bindings = {
      DB: env.DB,
      TRACKS: env.TRACKS,
      JWT_SIGNING_KEY: env.JWT_SIGNING_KEY,
      APPLE_AUDIENCES: env.APPLE_AUDIENCES,
      POSTPROCESS: failing,
    };
    const response = await app.request(
      "/api/me/privacy-zones",
      json("POST", { lat: 0, lon: 0, radiusM: 300 }, owner.accessToken),
      bindings,
      createExecutionContext(),
    );
    expect(response.status).toBe(503);
    const list = await api("/me/privacy-zones", { headers: bearer(owner.accessToken) });
    expect(await list.json()).toEqual({ zones: [] });
    // The rollback is itself a zone change; its reprocessing is left marked, not lost.
    const marker = await zonesMarker(owner.user.id);
    expect(marker.queued).toBeLessThan(marker.version);
    expect(await sweepPendingZoneChanges(env, createExecutionContext())).toBeGreaterThanOrEqual(1);
    const after = await zonesMarker(owner.user.id);
    expect(after.queued).toBe(after.version);
  });

  it("reprocesses a zone change inline, bounded, without a queue", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await waitUntilProcessed(owner.accessToken, id);
    await drizzle(env.DB)
      .update(sessions)
      .set({ publicZonesVersion: null, visibility: "public" })
      .where(eq(sessions.id, id));
    await processInline({ DB: env.DB, TRACKS: env.TRACKS }, [
      { v: 1, kind: "user", userId: owner.user.id },
    ]);
    expect((await row(id)).publicZonesVersion).not.toBeNull();
  });
});

describe("scoped re-check of #72", { timeout: 30_000 }, () => {
  const south = (s: Record<string, unknown>) => (s.bounds as { south: number } | null)?.south;
  const addZone = (token: string) =>
    api("/me/privacy-zones", json("POST", { lat: 0, lon: 0, radiusM: 300 }, token));
  const failingQueue = {
    send: async () => Promise.reject(new Error("down")),
    sendBatch: async () => Promise.reject(new Error("down")),
  };
  /** The app with a queue that rejects every send. */
  const withFailingQueue = (path: string, init: RequestInit) =>
    createApp().request(
      `/api${path}`,
      init,
      {
        DB: env.DB,
        TRACKS: env.TRACKS,
        JWT_SIGNING_KEY: env.JWT_SIGNING_KEY,
        APPLE_AUDIENCES: env.APPLE_AUDIENCES,
        POSTPROCESS: failingQueue,
      },
      createExecutionContext(),
    );
  const marker = async (userId: string) => {
    const [m] = await drizzle(env.DB)
      .select({ version: users.zonesVersion, queued: users.zonesQueuedVersion })
      .from(users)
      .where(eq(users.id, userId));
    if (!m) throw new Error("no user");
    return m;
  };

  it("uses the visible fixes to build the WeatherKit time range", async () => {
    const owner = await signIn();
    expect((await addZone(owner.accessToken)).status).toBe(201);
    const id = crypto.randomUUID();
    // Starts at 23:57 UTC; the zone hides the first 300 s, past midnight.
    const doc = { ...track(id, line(100)), startedAt: "2022-01-01T23:57:00.000Z" };
    await upload(owner, id, doc);
    await waitUntilProcessed(owner.accessToken, id);
    await drizzle(env.DB).update(sessions).set({ visibility: "public" }).where(eq(sessions.id, id));
    const before = weatherKitRequests.length;
    expect((await getSession(null, id)).wind).toMatchObject({ source: "weatherkit" });
    expect(weatherKitRequests.slice(before).map((u) => u.searchParams.get("hourlyStart"))).toEqual([
      "2022-01-01T23:00:00.000Z",
    ]);
  });

  it("does nothing when deleting an unknown zone", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)));
    await waitUntilProcessed(owner.accessToken, id);
    const before = await marker(owner.user.id);
    const response = await withFailingQueue(`/me/privacy-zones/${crypto.randomUUID()}`, {
      method: "DELETE",
      headers: bearer(owner.accessToken),
    });
    expect(response.status).toBe(204);
    expect(await marker(owner.user.id)).toEqual(before);
    expect((await row(id)).publicZonesVersion).toBe(before.version);
  });

  it("keeps a failed delete's reprocessing until an upload or the sweep queues it", async () => {
    const owner = await signIn();
    const zone = (await (await addZone(owner.accessToken)).json()) as { id: string };
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(100)));
    await waitUntilProcessed(owner.accessToken, id);

    const response = await withFailingQueue(`/me/privacy-zones/${zone.id}`, {
      method: "DELETE",
      headers: bearer(owner.accessToken),
    });
    expect(response.status).toBe(503);
    const pending = await marker(owner.user.id);
    expect(pending.queued).toBeLessThan(pending.version);
    expect((await row(id)).publicZonesVersion).toBeNull();

    // The next upload, with a working queue, queues it and the data comes back.
    const other = crypto.randomUUID();
    await upload(owner, other, track(other, line(10)));
    const caught = await marker(owner.user.id);
    expect(caught.queued).toBe(caught.version);
    const theirs = await waitUntilProcessed(owner.accessToken, id, () => true);
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    expect(theirs.processing).toBe("done");
    const shared = await waitUntilProcessed(null, id, (s) => s.bounds !== null);
    expect(south(shared)).toBe(0);
  });

  it("reports an upload that another one replaced after it attached", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, line(10)));
    const db = drizzle(env.DB);
    const input = { id, userId: owner.user.id, revision: 0 };
    const keyA = trackKey(userPrefix(owner.user.id), id, 0);
    const keyB = trackKey(userPrefix(owner.user.id), id, 0);
    const a = await gzip(JSON.stringify(track(id, line(20))));
    const b = await gzip(JSON.stringify(track(id, line(30))));
    // A attaches; B attaches before A reads the row back.
    const first = await storeTrack(
      db,
      env.TRACKS,
      { ...input, key: keyA, bytes: a },
      {
        afterAttach: async () => {
          await storeTrack(db, env.TRACKS, { ...input, key: keyB, bytes: b });
        },
      },
    );
    expect(first).toMatchObject({ kind: "attached", replaced: true });
    expect((await row(id)).trackKey).toBe(keyB);
    expect(await env.TRACKS.head(keyA)).toBeNull();
  });

  it("keeps migration 0007 as previews applied it, with the later columns in 0008", () => {
    const byName = Object.fromEntries(
      env.TEST_MIGRATIONS.map((m) => [m.name, m.queries.join("\n")]),
    );
    const first = byName["0007_session_postprocessing.sql"] ?? "";
    const second = byName["0008_public_zones_version.sql"] ?? "";
    expect(first.match(/ALTER TABLE/g)).toHaveLength(9);
    expect(first).not.toMatch(/public_zones_version|public_track_started_at|zones_version/);
    expect(second).toMatch(/public_zones_version/);
    expect(second).toMatch(/zones_queued_version/);
  });
});

describe("route previews", { timeout: 30_000 }, () => {
  const zone = { lat: 0, lon: 0, radiusM: 300 };
  /**
   * A northbound line from 0,0 at 1 Hz, 10 m apart: `line` has a fix every 10 s, which the
   * session map (and so the preview) splits into runs of one fix with nothing to draw.
   */
  const route = (count: number): Fix[] =>
    Array.from({ length: count }, (_, i) => [i, Number((i * 10 * DEG_PER_M).toFixed(7)), 0]);
  const addZone = (token: string) => api("/me/privacy-zones", json("POST", zone, token));
  const points = (s: Record<string, unknown>) =>
    decodePolyline((s.preview as RoutePreview | undefined)?.polyline ?? "");
  const hasPreview = (s: Record<string, unknown>) => s.processing === "done" && "preview" in s;
  const record = async (id: string) => parsePreviewRecord((await row(id)).previewJson);

  async function listed(token: string, id: string) {
    const response = await api("/sessions?limit=100", { headers: bearer(token) });
    expect(response.status).toBe(200);
    const body = (await response.json()) as { sessions: Record<string, unknown>[] };
    const item = body.sessions.find((s) => s.id === id);
    if (!item) throw new Error("not listed");
    return item;
  }

  /** As if processed before previews existed. */
  const clearPreviews = (id: string) =>
    drizzle(env.DB)
      .update(sessions)
      .set({ previewJson: null, previewRequestedAt: null })
      .where(eq(sessions.id, id));

  /** A processed session the owner can list, with its preview cleared. */
  async function behindSession(owner: SignIn) {
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(10)));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    await clearPreviews(id);
    return id;
  }

  /** The rows GET /sessions reads, as the backfill gets them. */
  const readable = async (ids: string[]) =>
    selectReadableSessions(drizzle(env.DB)).where(inArray(sessions.id, ids));

  /** A TRACKS binding that counts reads. */
  const countingTracks = () => {
    const gets = { count: 0 };
    const tracks = {
      get: (key: string) => {
        gets.count += 1;
        return env.TRACKS.get(key);
      },
    } as unknown as R2Bucket;
    return { gets, tracks };
  };

  it("lists the owner's whole route, and shows others none of what a zone hides", async () => {
    const owner = await signIn();
    const other = await signIn();
    expect((await addZone(owner.accessToken)).status).toBe(201);
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const r = await row(id);
    expect(await record(id)).toMatchObject({
      v: ROUTE_PREVIEW_VERSION,
      etag: r.trackEtag,
      zonesVersion: r.publicZonesVersion,
    });

    const mine = await listed(owner.accessToken, id);
    expect(mine.preview).toMatchObject({ v: ROUTE_PREVIEW_VERSION, breaks: [] });
    expect(points(mine)[0]).toEqual({ lat: 0, lon: 0 });
    expect(points(mine).some((p) => insideZone(p, [zone]))).toBe(true);
    expect((mine.preview as RoutePreview).bins).toMatch(/^[0-4]+$/);

    for (const theirs of [await getSession(null, id), await getSession(other.accessToken, id)]) {
      expect(theirs.isOwner).toBe(false);
      const visible = points(theirs);
      expect(visible.length).toBeGreaterThanOrEqual(2);
      expect(visible.some((p) => insideZone(p, [zone]))).toBe(false);
      expect(Math.min(...visible.map((p) => p.lat))).toBeGreaterThan(300 * DEG_PER_M);
    }
  });

  it("stops serving a public preview the moment a zone is added, then cuts the new one", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "unlisted" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    expect(points(await getSession(null, id))[0]).toEqual({ lat: 0, lon: 0 });

    // The zone request queues the reprocessing; here it may already have run, so check only
    // what a viewer could see.
    expect((await addZone(owner.accessToken)).status).toBe(201);
    const right = await getSession(null, id);
    expect(points(right).some((p) => insideZone(p, [zone]))).toBe(false);
    const cut = await waitUntilProcessed(null, id, hasPreview);
    expect(points(cut).length).toBeGreaterThanOrEqual(2);
    expect(points(cut).some((p) => insideZone(p, [zone]))).toBe(false);
    // The owner's preview is untouched by zones.
    expect(points(await getSession(owner.accessToken, id))[0]).toEqual({ lat: 0, lon: 0 });
  });

  it("serves no public preview cut at an older zones version", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const before = await row(id);
    await drizzle(env.DB)
      .update(users)
      .set({ zonesVersion: (before.publicZonesVersion ?? 0) + 1 })
      .where(eq(users.id, owner.user.id));
    expect("preview" in (await getSession(null, id))).toBe(false);
    expect("preview" in (await getSession(owner.accessToken, id))).toBe(true);
  });

  it("never serves a preview an older Worker left behind after a rollback", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(100)));
    await api(`/sessions/${id}`, json("PATCH", { visibility: "public" }, owner.accessToken));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const before = await row(id);
    const stale = before.previewJson;
    expect(points(await getSession(null, id))[0]).toEqual({ lat: 0, lon: 0 });

    // A Worker without previews adds a zone (bumping the version, clearing the public_*
    // columns it knows) and reprocesses: it writes current public data at the new version
    // and leaves preview_json, cut without the zone, as it was.
    const version = (before.publicZonesVersion ?? 0) + 1;
    const db = drizzle(env.DB);
    await db.update(users).set({ zonesVersion: version }).where(eq(users.id, owner.user.id));
    await db
      .update(sessions)
      .set({ publicZonesVersion: version, publicMinLat: 300 * DEG_PER_M })
      .where(eq(sessions.id, id));
    expect((await row(id)).previewJson).toBe(stale);
    const theirs = await getSession(null, id);
    expect(theirs.bounds).not.toBeNull();
    expect("preview" in theirs).toBe(false);
    // The owner's preview does not depend on zones.
    expect(points(await getSession(owner.accessToken, id))[0]).toEqual({ lat: 0, lon: 0 });

    // It then replaces the track (clearing only the columns it knows) and processes it.
    await db
      .update(sessions)
      .set({ trackEtag: "older-worker-etag", processedEtag: "older-worker-etag" })
      .where(eq(sessions.id, id));
    expect("preview" in (await getSession(owner.accessToken, id))).toBe(false);
    expect("preview" in (await getSession(null, id))).toBe(false);
  });

  it("recomputes a preview whose zones fell behind, and backfills it from the list", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(100)));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const before = await row(id);
    const version = (before.publicZonesVersion ?? 0) + 1;
    const db = drizzle(env.DB);
    await db.update(users).set({ zonesVersion: version }).where(eq(users.id, owner.user.id));
    // As an older Worker would leave it: public data current, the preview record not.
    await db.update(sessions).set({ publicZonesVersion: version }).where(eq(sessions.id, id));
    expect(await processSession(env, await messageFor(id))).toBe("processed");
    expect(await record(id)).toMatchObject({ zonesVersion: version });
    expect(await processSession(env, await messageFor(id))).toBe("skipped_done");
  });

  it("backfills a session processed before previews existed when the list shows it", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    expect("preview" in (await getSession(owner.accessToken, id))).toBe(false);
    const first = await listed(owner.accessToken, id);
    expect(first.processing).toBe("done");
    expect("preview" in first).toBe(false);
    const deadline = Date.now() + 20_000;
    while (!("preview" in (await listed(owner.accessToken, id)))) {
      if (Date.now() > deadline) throw new Error("not backfilled");
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    expect((await record(id))?.v).toBe(ROUTE_PREVIEW_VERSION);
    expect((await row(id)).previewRequestedAt).not.toBeNull();
  });

  it("queues a listed session once per cooldown, however often or concurrently it is listed", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const sendBatch = vi.fn(async () => {});
    const queued = { ...env, POSTPROCESS: { sendBatch, send: vi.fn() } as unknown as Queue };
    const rows = await readable([id]);
    const now = Date.now();
    // Ten refreshes, five of them at once.
    const counts = await Promise.all(
      Array.from({ length: 5 }, () => queuePreviewBackfill(queued, rows, now)),
    );
    for (let i = 0; i < 5; i++) counts.push(await queuePreviewBackfill(queued, rows, now + i));
    expect(counts.reduce((a, b) => a + b, 0)).toBe(1);
    expect(sendBatch).toHaveBeenCalledExactlyOnceWith([
      {
        body: {
          v: 1,
          sessionId: id,
          userId: owner.user.id,
          revision: 0,
          etag: rows[0]?.session.trackEtag,
        },
      },
    ]);
    // Rows read before the mark still carry the old time; the database decides.
    expect(await queuePreviewBackfill(queued, await readable([id]), now + 1000)).toBe(0);
    // After the cooldown, once more.
    const later = now + PREVIEW_REQUEST_COOLDOWN_MS;
    expect(await queuePreviewBackfill(queued, await readable([id]), later)).toBe(1);
  });

  it("queues only processed sessions whose preview is behind", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(10)));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const [current] = await readable([id]);
    if (!current) throw new Error("no row");
    const behind = { ...current, session: { ...current.session, previewJson: null } };
    const variants = [
      current,
      { ...behind, session: { ...behind.session, postprocessStatus: "invalid" as const } },
      { ...behind, session: { ...behind.session, processedEtag: null } },
      { ...behind, session: { ...behind.session, trackKey: null, trackEtag: null } },
      { ...behind, session: { ...behind.session, previewRequestedAt: Date.now() } },
    ];
    const sendBatch = vi.fn(async () => {});
    const queued = { ...env, POSTPROCESS: { sendBatch, send: vi.fn() } as unknown as Queue };
    for (const variant of variants) expect(await queuePreviewBackfill(queued, [variant])).toBe(0);
    // A record at other zones is behind too.
    const atOtherZones = { ...current, zonesVersion: (current.zonesVersion ?? 0) + 1 };
    expect(await queuePreviewBackfill(queued, [atOtherZones])).toBe(1);
    expect(sendBatch).toHaveBeenCalledOnce();
  });

  it("processes at most a few sessions inline without a queue", async () => {
    const owner = await signIn();
    const ids: string[] = [];
    for (let i = 0; i < PREVIEW_BACKFILL_INLINE + 1; i++) ids.push(await behindSession(owner));
    const rows = await readable(ids);
    expect(await queuePreviewBackfill({ DB: env.DB, TRACKS: env.TRACKS }, rows)).toBe(
      PREVIEW_BACKFILL_INLINE,
    );
    const done = await Promise.all(ids.map(async (id) => (await record(id)) !== null));
    expect(done.filter(Boolean)).toHaveLength(PREVIEW_BACKFILL_INLINE);
    // The one left over was not marked, so the next list queues it.
    expect(
      await queuePreviewBackfill({ DB: env.DB, TRACKS: env.TRACKS }, await readable(ids)),
    ).toBe(1);
  });

  it("lets one delivery at a time read a track; a duplicate retries without reading it", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const message = await messageFor(id);
    const { gets, tracks } = countingTracks();
    const results = await Promise.allSettled([
      processSession({ ...env, TRACKS: tracks }, message),
      processSession({ ...env, TRACKS: tracks }, message),
    ]);
    expect(gets.count).toBe(1);
    const outcomes = results.map((r) => (r.status === "fulfilled" ? r.value : r.reason));
    expect(outcomes).toContain("processed");
    expect(outcomes.some((o) => o instanceof Claimed || o === "skipped_done")).toBe(true);
    // Released by the write.
    expect((await row(id)).postprocessClaimedAt).toBeNull();

    // A claim held by a delivery that never finished holds until it expires.
    await clearPreviews(id);
    await drizzle(env.DB)
      .update(sessions)
      .set({ postprocessClaimedAt: Date.now() })
      .where(eq(sessions.id, id));
    await expect(processSession({ ...env, TRACKS: tracks }, message)).rejects.toBeInstanceOf(
      Claimed,
    );
    expect(gets.count).toBe(1);
    await drizzle(env.DB)
      .update(sessions)
      .set({ postprocessClaimedAt: Date.now() - POSTPROCESS_CLAIM_MS - 1 })
      .where(eq(sessions.id, id));
    expect(await processSession({ ...env, TRACKS: tracks }, message)).toBe("processed");
  });

  it("releases its claim when processing fails, so the retry can go ahead", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const broken = {
      get: async () => {
        throw new Error("R2 is unavailable");
      },
    } as unknown as R2Bucket;
    await expect(processSession({ ...env, TRACKS: broken }, await messageFor(id))).rejects.toThrow(
      "R2 is unavailable",
    );
    expect((await row(id)).postprocessClaimedAt).toBeNull();
    expect(await processSession(env, await messageFor(id))).toBe("processed");
  });

  it("re-reads under the claim, so a delivery that checked before another finished stops", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const message = await messageFor(id);
    const { gets, tracks } = countingTracks();
    // B finds the work not done; A then processes and releases before B claims.
    const outcome = await processSession({ ...env, TRACKS: tracks }, message, {
      hooks: {
        beforeClaim: async () => {
          expect(await processSession({ ...env, TRACKS: tracks }, message)).toBe("processed");
        },
      },
    });
    expect(outcome).toBe("skipped_done");
    expect(gets.count).toBe(1);
    expect((await row(id)).postprocessClaimedAt).toBeNull();
  });

  it("never lets a delivery whose claim expired write over or release its successor's", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const message = await messageFor(id);
    // A successor claims only once this delivery's claim has expired, so later than it.
    const successor = Date.now() + POSTPROCESS_CLAIM_MS + 1000;
    const db = drizzle(env.DB);
    // A stalls past its claim; B takes the session over before A writes.
    const stalled = processSession(env, message, {
      hooks: {
        afterDerive: async () => {
          await db
            .update(sessions)
            .set({ postprocessClaimedAt: successor, postprocessClaimToken: "successor" })
            .where(eq(sessions.id, id));
        },
      },
    });
    await expect(stalled).rejects.toBeInstanceOf(Claimed);
    const r = await row(id);
    expect(r.postprocessClaimedAt).toBe(successor);
    expect(r.postprocessClaimToken).toBe("successor");
    expect(parsePreviewRecord(r.previewJson)).toBeNull();
  });

  it("clears its cooldown marks when the queue rejects the batch", async () => {
    const owner = await signIn();
    const [id, other] = [await behindSession(owner), await behindSession(owner)];
    const now = Date.now();
    const db = drizzle(env.DB);
    const failing = {
      ...env,
      POSTPROCESS: {
        sendBatch: vi.fn(async () => {
          // Another request marks `other` meanwhile (as after a cooldown); its mark stays.
          await db
            .update(sessions)
            .set({ previewRequestedAt: now + 5, previewRequestToken: "another request" })
            .where(eq(sessions.id, other));
          throw new Error("queue unavailable");
        }),
        send: vi.fn(),
      } as unknown as Queue,
    };
    await expect(queuePreviewBackfill(failing, await readable([id, other]), now)).rejects.toThrow(
      "queue unavailable",
    );
    expect((await row(id)).previewRequestedAt).toBeNull();
    expect((await row(other)).previewRequestedAt).toBe(now + 5);
    expect((await row(other)).previewRequestToken).toBe("another request");
    const sendBatch = vi.fn(async () => {});
    const queued = { ...env, POSTPROCESS: { sendBatch, send: vi.fn() } as unknown as Queue };
    expect(await queuePreviewBackfill(queued, await readable([id]), now + 10)).toBe(1);
  });

  /** The app without a queue binding, as on previews and self-hosted copies without Queues. */
  const noQueueRequest = (path: string, init: RequestInit, db: D1Database = env.DB) => {
    const ctx = createExecutionContext();
    const response = createApp().request(
      `/api${path}`,
      init,
      {
        DB: db,
        TRACKS: env.TRACKS,
        JWT_SIGNING_KEY: env.JWT_SIGNING_KEY,
        APPLE_AUDIENCES: env.APPLE_AUDIENCES,
      },
      ctx,
    );
    return { ctx, response };
  };
  const noQueueZone = async (token: string, db?: D1Database) => {
    // Far from the routes, so only the zones version matters.
    const { ctx, response } = noQueueRequest(
      "/me/privacy-zones",
      json("POST", { lat: 10, lon: 10, radiusM: 100 }, token),
      db,
    );
    expect((await response).status).toBe(201);
    await waitOnExecutionContext(ctx);
  };
  /** A D1 binding whose statements matching `pattern` fail, as an outage would. */
  const failing = (pattern: RegExp): D1Database =>
    new Proxy(env.DB, {
      get(target, property) {
        if (property === "prepare") {
          return (query: string) => {
            if (pattern.test(query)) throw new Error("D1 is unavailable");
            return target.prepare(query);
          };
        }
        const value = Reflect.get(target, property);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  const STALE_QUERY = /"track_etag" from "sessions" inner join "users"/;
  const REQUEUE_LOOKUP = /select "zones_version", "zones_queued_version" from "users"/;
  const INLINE_LOOKUP = /^select "zones_version" from "users"/;
  const zoneState = async (userId: string) => {
    const [state] = await drizzle(env.DB)
      .select({ version: users.zonesVersion, queued: users.zonesQueuedVersion })
      .from(users)
      .where(eq(users.id, userId));
    if (!state) throw new Error("no user");
    return state;
  };
  /** A gate a test opens to let a blocked delivery go on. */
  const gate = () => {
    let open = () => {};
    const opened = new Promise<void>((resolve) => {
      open = resolve;
    });
    return { open, opened };
  };
  const untilClaimed = async (id: string) => {
    const deadline = Date.now() + 10_000;
    while ((await row(id)).postprocessClaimToken === null) {
      if (Date.now() > deadline) throw new Error("never claimed");
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  };

  it("refreshes a user's other sessions inline when one is claimed, and leaves it to the sweep", async () => {
    const owner = await signIn();
    const ids: string[] = [];
    for (let i = 0; i < 3; i++) {
      const id = crypto.randomUUID();
      await upload(owner, id, track(id, route(10)));
      await waitUntilProcessed(owner.accessToken, id, hasPreview);
      ids.push(id);
    }
    // The zone refresh goes in ID order; a preview backfill delivery holds the first.
    const [busy, ...rest] = [...ids].sort() as [string, ...string[]];
    await clearPreviews(busy);
    const held = gate();
    const backfill = processSession(env, await messageFor(busy), {
      hooks: { afterDerive: () => held.opened },
    });
    await untilClaimed(busy);

    await noQueueZone(owner.accessToken);
    const { version } = await zoneState(owner.user.id);
    for (const id of rest) expect((await row(id)).publicZonesVersion).toBe(version);
    expect((await row(busy)).publicZonesVersion).not.toBe(version);
    // Not marked queued, so the sweep tries again.
    expect((await zoneState(owner.user.id)).queued).toBeLessThan(version);

    // The backfill notices the zones changed under it and recomputes at the new version.
    held.open();
    expect(await backfill).toBe("processed");
    expect((await row(busy)).publicZonesVersion).toBe(version);
    const ctx = createExecutionContext();
    expect(
      await sweepPendingZoneChanges({ DB: env.DB, TRACKS: env.TRACKS }, ctx),
    ).toBeGreaterThanOrEqual(1);
    await waitOnExecutionContext(ctx);
    expect((await zoneState(owner.user.id)).queued).toBe(version);
  });

  it("leaves a zone change for the sweep when its inline refresh cannot even start", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(10)));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    const noQueue = { DB: env.DB, TRACKS: env.TRACKS };

    // The stale-session query fails during the zone change's own refresh.
    await noQueueZone(owner.accessToken, failing(STALE_QUERY));
    const { version } = await zoneState(owner.user.id);
    expect((await zoneState(owner.user.id)).queued).toBeLessThan(version);
    expect((await row(id)).publicZonesVersion).not.toBe(version);

    // The sweep's user lookup fails: nothing is marked.
    const lookupDown = createExecutionContext();
    await sweepPendingZoneChanges({ ...noQueue, DB: failing(REQUEUE_LOOKUP) }, lookupDown);
    await waitOnExecutionContext(lookupDown);
    expect((await zoneState(owner.user.id)).queued).toBeLessThan(version);

    // An inline user message whose lookup fails: nothing is marked either.
    await processInline({ ...noQueue, DB: failing(INLINE_LOOKUP) }, [
      { v: 1, kind: "user", userId: owner.user.id },
    ]);
    expect((await zoneState(owner.user.id)).queued).toBeLessThan(version);

    // The next sweep goes through.
    const ctx = createExecutionContext();
    expect(await sweepPendingZoneChanges(noQueue, ctx)).toBeGreaterThanOrEqual(1);
    await waitOnExecutionContext(ctx);
    expect((await row(id)).publicZonesVersion).toBe(version);
    expect((await zoneState(owner.user.id)).queued).toBe(version);
  });

  it("never lets an older inline refresh that finishes late move a newer mark back", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(id, route(10)));
    await waitUntilProcessed(owner.accessToken, id, hasPreview);
    await noQueueZone(owner.accessToken);
    const older = (await zoneState(owner.user.id)).version;
    await noQueueZone(owner.accessToken);
    const newer = await zoneState(owner.user.id);
    expect(newer.queued).toBe(newer.version);
    // A third change whose refresh fails leaves the session behind (and unmarked).
    await noQueueZone(owner.accessToken, failing(STALE_QUERY));
    expect((await zoneState(owner.user.id)).queued).toBe(newer.version);

    // The refresh of the older change finishes now, failing on the session…
    const broken = {
      get: async () => {
        throw new Error("R2 is unavailable");
      },
    } as unknown as R2Bucket;
    expect(await refreshUserInline({ DB: env.DB, TRACKS: broken }, owner.user.id, older)).toBe(
      false,
    );
    expect((await zoneState(owner.user.id)).queued).toBe(newer.version);
    // …or succeeding: either way the newer mark stays.
    expect(await refreshUserInline({ DB: env.DB, TRACKS: env.TRACKS }, owner.user.id, older)).toBe(
      true,
    );
    expect((await zoneState(owner.user.id)).queued).toBe(newer.version);
  });

  it("never lets a stale delivery release a claim taken in the same millisecond", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const first = await messageFor(id);
    const now = Date.now();
    const clock = vi.spyOn(Date, "now").mockReturnValue(now);
    try {
      const db = drizzle(env.DB);
      const held = gate();
      let successor: Promise<unknown> | undefined;
      const stale = await processSession(env, first, {
        hooks: {
          afterDerive: async () => {
            if (successor) return;
            // The track is replaced (clearing A's claim), and B claims the new one at the
            // same millisecond A claimed the old.
            const bytes = await gzip(JSON.stringify(track(id, route(12))));
            const key = trackKey(userPrefix(owner.user.id), id, 0);
            await storeTrack(db, env.TRACKS, {
              id,
              userId: owner.user.id,
              revision: 0,
              key,
              bytes,
            });
            successor = processSession(env, await messageFor(id), {
              hooks: { afterDerive: () => held.opened },
            });
            await untilClaimed(id);
          },
        },
      });
      expect(stale).toBe("skipped_stale");
      const r = await row(id);
      expect(r.postprocessClaimedAt).toBe(now);
      expect(r.postprocessClaimToken).not.toBeNull();
      held.open();
      expect(await successor).toBe("processed");
      expect((await row(id)).postprocessClaimToken).toBeNull();
    } finally {
      clock.mockRestore();
    }
  });

  it("never lets a failed request clear a mark another one set in the same millisecond", async () => {
    const owner = await signIn();
    const id = await behindSession(owner);
    const listed = await readable([id]);
    const now = Date.now();
    const sendBatch = vi.fn(async () => {});
    const ok = { ...env, POSTPROCESS: { sendBatch, send: vi.fn() } as unknown as Queue };
    const failingQueue = {
      ...env,
      POSTPROCESS: {
        sendBatch: vi.fn(async () => {
          // The track is replaced (clearing this request's mark), and another request that
          // listed the session marks it at the same millisecond.
          const bytes = await gzip(JSON.stringify(track(id, route(12))));
          const key = trackKey(userPrefix(owner.user.id), id, 0);
          await storeTrack(drizzle(env.DB), env.TRACKS, {
            id,
            userId: owner.user.id,
            revision: 0,
            key,
            bytes,
          });
          expect(await queuePreviewBackfill(ok, listed, now)).toBe(1);
          throw new Error("queue unavailable");
        }),
        send: vi.fn(),
      } as unknown as Queue,
    };
    await expect(queuePreviewBackfill(failingQueue, listed, now)).rejects.toThrow(
      "queue unavailable",
    );
    const r = await row(id);
    expect(r.previewRequestedAt).toBe(now);
    expect(r.previewRequestToken).not.toBeNull();
  });

  it("marks tracks without a usable route as done, with no preview to backfill", async () => {
    const owner = await signIn();
    const id = crypto.randomUUID();
    await upload(owner, id, track(crypto.randomUUID(), route(10)));
    await waitUntilProcessed(owner.accessToken, id, (s) => s.processing === "invalid");
    const r = await row(id);
    expect(await record(id)).toMatchObject({
      v: ROUTE_PREVIEW_VERSION,
      etag: r.trackEtag,
      owner: null,
      shared: null,
    });
    expect("preview" in (await listed(owner.accessToken, id))).toBe(false);
    expect(await queuePreviewBackfill(env, await readable([id]))).toBe(0);
  });
});
