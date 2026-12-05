import { z } from "@hono/zod-openapi";
import {
  and,
  asc,
  eq,
  gt,
  inArray,
  isNotNull,
  isNull,
  lt,
  lte,
  ne,
  or,
  type SQL,
  sql,
} from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { privacyZones, type Session, sessions, users } from "../db/schema";
import { logFailure } from "./logging";
import { ROUTE_PREVIEW_VERSION, type RoutePreview, routePreviews } from "./route-preview";
import type { Zone } from "./session-privacy";
import { parseGzippedJson, SHARED_TRACK_MAX_INFLATED_BYTES, TrackTooLarge } from "./track";
import { deriveTrack, InvalidTrack, type TrackDerived } from "./track-derived";

// Upload post-processing (docs/PLAN.md §7). A track upload enqueues one message per
// (session, revision, track ETag); the consumer derives the bounds, start geohash and time
// range from the stored track. Every
// write is conditional on the row still holding that exact track, so duplicates, stale
// revisions and deleted sessions are dropped, and redelivery is harmless.
//
// Public data (public_*) is cut with the owner's privacy zones. It carries the
// users.zones_version it was computed at, is written only while that version is still
// current, and is served only while it matches (routes/sessions.ts). A zone change bumps
// the version in the same D1 batch, so no box or time computed without a zone is ever
// served after the zone exists, and queues one `user` message that requeues every
// session whose public data is behind.
//
// Memory: the track is inflated as a stream with the shared-track caps from #64
// (SHARED_TRACK_MAX_INFLATED_BYTES, SHARED_TRACK_MAX_FIXES). A larger track is marked
// `too_large` and gets no derived data, as it gets no shared copy.
//
// Route previews (lib/route-preview.ts) are derived in the same pass: the owner's from the
// whole track, everyone else's cut with the zones like the public box. Both go in one record
// with the track ETag, zones version and ROUTE_PREVIEW_VERSION they were computed from;
// readers serve a preview only while those still match the row and the owner's zones, so no
// other writer (an older Worker after a rollback, say) can make a stale one current. Sessions
// whose preview is behind are queued again when a session list shows them, at most once per
// PREVIEW_REQUEST_COOLDOWN_MS (queuePreviewBackfill).
//
// One delivery works on a track at a time: it claims the row (postprocess_claimed_at) before
// reading R2, and a concurrent duplicate retries later instead of repeating the work.

export const SessionMessage = z.object({
  v: z.literal(1),
  kind: z.literal("session").optional(),
  sessionId: z.string().uuid(),
  userId: z.string().min(1),
  revision: z.number().int().min(0),
  etag: z.string().min(1),
});
/** Requeue the user's sessions whose public data predates their zones, from `after` on. */
export const UserMessage = z.object({
  v: z.literal(1),
  kind: z.literal("user"),
  userId: z.string().min(1),
  after: z.string().optional(),
});
export const PostprocessMessage = z.union([UserMessage, SessionMessage]);
export type SessionMessage = z.infer<typeof SessionMessage>;
export type UserMessage = z.infer<typeof UserMessage>;
export type PostprocessMessage = z.infer<typeof PostprocessMessage>;

/** Sessions a `user` message requeues before passing the rest to a follow-up message. */
export const USER_PAGE = 50;
/** Without a queue, how many sessions one zone change reprocesses inline (waitUntil). */
export const INLINE_USER_LIMIT = 20;

const PUBLIC_FIELDS = {
  publicMinLat: null,
  publicMinLon: null,
  publicMaxLat: null,
  publicMaxLon: null,
  publicTrackStartedAt: null,
  publicTrackEndedAt: null,
  publicZonesVersion: null,
} as const;

/** The columns post-processing owns, cleared whenever the attached track changes. */
export const CLEARED_DERIVED = {
  processedEtag: null,
  postprocessStatus: null,
  trackStartedAt: null,
  trackEndedAt: null,
  minLat: null,
  minLon: null,
  maxLat: null,
  maxLon: null,
  startGeohash: null,
  previewJson: null,
  previewRequestedAt: null,
  previewRequestToken: null,
  postprocessClaimedAt: null,
  postprocessClaimToken: null,
  ...PUBLIC_FIELDS,
} as const;

/** Retry delays for a failed message: 30 s, 1, 2, 4, 8 min (wrangler.jsonc max_retries 5). */
export const retryDelaySeconds = (attempts: number) =>
  Math.min(30 * 2 ** Math.max(0, attempts - 1), 3600);

type Db = ReturnType<typeof drizzle>;

/** What a message led to; tests read it, the queue handler acks or retries on it. */
export type Outcome =
  | "processed"
  | "skipped_stale"
  | "skipped_done"
  | "too_large"
  | "invalid"
  | "invalid_message"
  | "user_requeued";

export class RetryLater extends Error {}
/** Another delivery holds the track's claim; this one retries after it. */
export class Claimed extends RetryLater {}

/** How long a delivery's claim on a track holds before another delivery may take over. */
export const POSTPROCESS_CLAIM_MS = 60_000;

/** The stored route previews (sessions.preview_json) and what they were computed from. */
export type PreviewRecord = {
  v: number;
  /** The track object's ETag. */
  etag: string;
  /** users.zones_version the shared preview was cut at. */
  zonesVersion: number;
  owner: RoutePreview | null;
  shared: RoutePreview | null;
};

export function parsePreviewRecord(json: string | null): PreviewRecord | null {
  if (json === null) return null;
  try {
    const record = JSON.parse(json) as Partial<PreviewRecord> | null;
    if (
      typeof record !== "object" ||
      record === null ||
      typeof record.v !== "number" ||
      typeof record.etag !== "string" ||
      typeof record.zonesVersion !== "number"
    ) {
      return null;
    }
    return {
      v: record.v,
      etag: record.etag,
      zonesVersion: record.zonesVersion,
      owner: record.owner ?? null,
      shared: record.shared ?? null,
    };
  } catch {
    return null;
  }
}

/** Whether `record` holds this version's previews of track `etag` at `zonesVersion`. */
export const previewIsCurrent = (
  record: PreviewRecord | null,
  etag: string | null,
  zonesVersion: number | null | undefined,
): record is PreviewRecord =>
  record !== null &&
  record.v === ROUTE_PREVIEW_VERSION &&
  etag !== null &&
  record.etag === etag &&
  zonesVersion != null &&
  record.zonesVersion === zonesVersion;

/**
 * The preview for one viewer of a session, or null: the owner's while the record belongs to
 * the processed track; everyone else's only while it was also cut at `zonesVersion`, the
 * owner's current zones version.
 */
export function viewPreview(
  session: Pick<Session, "previewJson" | "trackEtag" | "processedEtag">,
  owner: boolean,
  zonesVersion: number | null | undefined,
): RoutePreview | null {
  const record = parsePreviewRecord(session.previewJson);
  if (
    record === null ||
    record.v !== ROUTE_PREVIEW_VERSION ||
    session.trackEtag === null ||
    record.etag !== session.trackEtag ||
    session.processedEtag !== session.trackEtag
  ) {
    return null;
  }
  if (owner) return record.owner;
  return previewIsCurrent(record, session.trackEtag, zonesVersion) ? record.shared : null;
}

/** The owner's zones and zones version, read in one batch (one snapshot). */
async function loadZones(
  db: Db,
  userId: string,
): Promise<{ zones: Zone[]; version: number } | null> {
  const [zones, owner] = await db.batch([
    db
      .select({ lat: privacyZones.lat, lon: privacyZones.lon, radiusM: privacyZones.radiusM })
      .from(privacyZones)
      .where(eq(privacyZones.userId, userId)),
    // A deleting account (lib/account-deletion.ts) gets no more processing.
    db
      .select({ version: users.zonesVersion })
      .from(users)
      .where(and(eq(users.id, userId), isNull(users.deletedAt))),
  ]);
  const version = owner[0]?.version;
  return version === undefined ? null : { zones, version };
}

/** True while the owner's zones version is still `version`. */
const zonesStillAt = (userId: string, version: number): SQL =>
  // Null, so false, for an account being deleted: no derived write lands after the lock.
  sql`(SELECT ${users.zonesVersion} FROM ${users} WHERE ${users.id} = ${userId} AND ${users.deletedAt} IS NULL) = ${version}`;

/** Whether others may be shown this session's public data, given the owner's version. */
export const publicIsCurrent = (
  s: Pick<Session, "publicZonesVersion">,
  zonesVersion: number | null | undefined,
) => zonesVersion != null && s.publicZonesVersion === zonesVersion;

export type ProcessDeps = {
  /** Test hooks that force interleavings. */
  hooks?: {
    /** After a delivery found the work not done, before it claims the track. */
    beforeClaim?: () => Promise<void>;
    afterDerive?: () => Promise<void>;
  };
};

type ProcessEnv = Pick<Env, "DB" | "TRACKS"> & { POSTPROCESS?: Queue<PostprocessMessage> };

/**
 * Processes one message. Returns the outcome, or throws when the message should be
 * retried (RetryLater or any D1/R2/queue failure).
 */
export async function processMessage(
  env: ProcessEnv,
  raw: unknown,
  deps: ProcessDeps = {},
): Promise<Outcome> {
  const parsed = PostprocessMessage.safeParse(raw);
  if (!parsed.success) return "invalid_message";
  const msg = parsed.data;
  if (msg.kind === "user") {
    await requeueUser(env, msg);
    return "user_requeued";
  }
  return processSession(env, msg, deps);
}

/** How many times a session message recomputes at once when zones change under it. */
const ZONE_RACE_ATTEMPTS = 3;

export async function processSession(
  env: ProcessEnv,
  raw: unknown,
  deps: ProcessDeps = {},
): Promise<Outcome> {
  const parsed = SessionMessage.safeParse(raw);
  if (!parsed.success) return "invalid_message";
  const msg = parsed.data;
  const db = drizzle(env.DB);
  // The row as long as it still holds this message's track. Each upload has its own key
  // (lib/track.ts), so the row's key and ETag identify the object.
  const holding = and(
    eq(sessions.id, msg.sessionId),
    eq(sessions.userId, msg.userId),
    isNull(sessions.deletedAt),
    eq(sessions.uploadRevision, msg.revision),
    eq(sessions.trackEtag, msg.etag),
  );
  const [attached] = await db.select({ key: sessions.trackKey }).from(sessions).where(holding);
  const attachedKey = attached?.key;
  if (!attachedKey) return "skipped_stale";
  const key: string = attachedKey;
  const current = and(holding, eq(sessions.trackKey, key));
  // This delivery's claim token, and whether the final write released it.
  let claim: string | null = null;
  let released = false;
  try {
    return await processClaimed();
  } finally {
    if (claim !== null && !released) {
      // Best effort: let the next delivery in at once rather than after the claim expires.
      await db
        .update(sessions)
        .set({ postprocessClaimedAt: null, postprocessClaimToken: null })
        .where(and(eq(sessions.id, msg.sessionId), eq(sessions.postprocessClaimToken, claim)))
        .catch((error: unknown) => logFailure("postprocess_retry", error));
    }
  }

  /** The owner's zones and whether this track's derived data is complete, or null if stale. */
  async function readState() {
    const [row] = await db
      .select({
        processedEtag: sessions.processedEtag,
        publicZonesVersion: sessions.publicZonesVersion,
        previewJson: sessions.previewJson,
      })
      .from(sessions)
      .where(current);
    if (!row) return null;
    const owner = await loadZones(db, msg.userId);
    if (!owner) return null;
    // Done only when processed from this track, public data is at the current zones, and
    // the previews are this version's, of this track, at these zones.
    const done =
      row.processedEtag === msg.etag &&
      publicIsCurrent(row, owner.version) &&
      previewIsCurrent(parsePreviewRecord(row.previewJson), msg.etag, owner.version);
    return { owner, done };
  }

  async function processClaimed(): Promise<Outcome> {
    // A duplicate that finds the work done exits without claiming anything.
    const before = await readState();
    if (!before) return "skipped_stale";
    if (before.done) return "skipped_done";
    await deps.hooks?.beforeClaim?.();

    // Claim the track before reading it, so a duplicate delivery does not repeat the work.
    // The claim expires by its time; only a write or release holding its random token lands.
    const now = Date.now();
    const token = crypto.randomUUID();
    const [claimed] = await db
      .update(sessions)
      .set({ postprocessClaimedAt: now, postprocessClaimToken: token })
      .where(
        and(
          current,
          or(
            isNull(sessions.postprocessClaimedAt),
            lte(sessions.postprocessClaimedAt, now - POSTPROCESS_CLAIM_MS),
          ),
        ),
      )
      .returning({ id: sessions.id });
    if (!claimed) throw new Claimed("another delivery is processing this track");
    claim = token;

    for (let attempt = 0; ; attempt++) {
      // Read again under the claim: another delivery may have finished since the check above.
      const state = await readState();
      if (!state) return "skipped_stale";
      if (state.done) return "skipped_done";
      const owner = state.owner;
      if (attempt >= ZONE_RACE_ATTEMPTS) throw new RetryLater("privacy zones keep changing");

      const object = await env.TRACKS.get(key);
      // Replaced or deleted since; the newer upload has its own message.
      if (!object || object.etag !== msg.etag) {
        await object?.body.cancel();
        return "skipped_stale";
      }
      let derived: TrackDerived | null = null;
      let previews: { owner: RoutePreview | null; shared: RoutePreview | null } | null = null;
      let status: "done" | "too_large" | "invalid" = "done";
      try {
        const parsed = await parseGzippedJson(object.body, SHARED_TRACK_MAX_INFLATED_BYTES);
        derived = deriveTrack(parsed, msg.sessionId, owner.zones);
        previews = previewsOf(parsed, owner.zones);
      } catch (error) {
        if (error instanceof TrackTooLarge) status = "too_large";
        else if (error instanceof InvalidTrack || error instanceof SyntaxError) status = "invalid";
        else if (error instanceof TypeError) {
          status = "invalid"; // corrupt gzip data
        } else throw error;
      }
      await deps.hooks?.afterDerive?.();
      // Written only while the owner's zones are still the ones read above.
      const [written] = await db
        .update(sessions)
        .set({
          processedEtag: msg.etag,
          postprocessStatus: status,
          trackStartedAt: derived?.startedAt ?? null,
          trackEndedAt: derived?.endedAt ?? null,
          minLat: derived?.bounds?.south ?? null,
          minLon: derived?.bounds?.west ?? null,
          maxLat: derived?.bounds?.north ?? null,
          maxLon: derived?.bounds?.east ?? null,
          startGeohash: derived?.startGeohash ?? null,
          publicMinLat: derived?.publicBounds?.south ?? null,
          publicMinLon: derived?.publicBounds?.west ?? null,
          publicMaxLat: derived?.publicBounds?.north ?? null,
          publicMaxLon: derived?.publicBounds?.east ?? null,
          publicTrackStartedAt: derived?.publicStartedAt ?? null,
          publicTrackEndedAt: derived?.publicEndedAt ?? null,
          previewJson: JSON.stringify({
            v: ROUTE_PREVIEW_VERSION,
            etag: msg.etag,
            zonesVersion: owner.version,
            owner: previews?.owner ?? null,
            shared: previews?.shared ?? null,
          } satisfies PreviewRecord),
          publicZonesVersion: owner.version,
          postprocessClaimedAt: null,
          postprocessClaimToken: null,
        })
        .where(
          and(
            current,
            zonesStillAt(msg.userId, owner.version),
            eq(sessions.postprocessClaimToken, claim),
          ),
        )
        .returning({ id: sessions.id });
      if (written) {
        released = true;
        return status === "done" ? "processed" : status;
      }
      // This claim expired and another delivery took it over: leave the work to that one.
      const [held] = await db
        .select({ token: sessions.postprocessClaimToken })
        .from(sessions)
        .where(current);
      if (held && held.token !== claim) {
        released = true;
        throw new Claimed("the claim expired and another delivery took over");
      }
      // Either the track changed (the next read returns stale) or the zones did: go again.
    }
  }
}

/**
 * Both route previews, or none when computing them fails: a preview is optional, so a bug
 * in it never holds up the bounds and times (nor retries the message forever).
 */
function previewsOf(track: unknown, zones: readonly Zone[]) {
  try {
    return routePreviews(track, zones);
  } catch (error) {
    logFailure("postprocess_preview_failed", error);
    return null;
  }
}

/** Sessions one list request queues for a preview at most: with a queue, and inline. */
export const PREVIEW_BACKFILL_QUEUED = 100;
export const PREVIEW_BACKFILL_INLINE = 3;
/** A session listed again within this time of being queued for a preview is not requeued. */
export const PREVIEW_REQUEST_COOLDOWN_MS = 10 * 60_000;
/** D1 binds at most 100 parameters a statement. */
const BACKFILL_CHUNK = 50;

type BackfillRow = {
  session: Pick<
    Session,
    | "id"
    | "userId"
    | "uploadRevision"
    | "trackKey"
    | "trackEtag"
    | "processedEtag"
    | "postprocessStatus"
    | "previewJson"
    | "previewRequestedAt"
  >;
  zonesVersion: number | null | undefined;
};

/**
 * Lazy backfill: queues the listed sessions whose previews are behind (processed before
 * previews existed, at an older ROUTE_PREVIEW_VERSION, or at older zones). Each session is
 * marked (preview_requested_at) with a conditional update first and queued only if this
 * request set the mark, so repeated or concurrent list requests queue it at most once per
 * PREVIEW_REQUEST_COOLDOWN_MS. Without a queue, it processes at most PREVIEW_BACKFILL_INLINE
 * sessions itself. Call it after the response (waitUntil). Returns how many it queued.
 */
export async function queuePreviewBackfill(
  env: ProcessEnv,
  rows: readonly BackfillRow[],
  now = Date.now(),
): Promise<number> {
  const limit = env.POSTPROCESS ? PREVIEW_BACKFILL_QUEUED : PREVIEW_BACKFILL_INLINE;
  const behind = rows
    .filter(
      ({ session: s, zonesVersion }) =>
        s.trackKey !== null &&
        s.trackEtag !== null &&
        s.processedEtag === s.trackEtag &&
        s.postprocessStatus === "done" &&
        !previewIsCurrent(parsePreviewRecord(s.previewJson), s.trackEtag, zonesVersion) &&
        (s.previewRequestedAt === null ||
          s.previewRequestedAt <= now - PREVIEW_REQUEST_COOLDOWN_MS),
    )
    .map(({ session }) => session)
    .slice(0, limit);
  if (behind.length === 0) return 0;

  const db = drizzle(env.DB);
  // This request's marks: the time is for the cooldown, the random token says whose they are.
  const token = crypto.randomUUID();
  const marked = new Set<string>();
  for (let i = 0; i < behind.length; i += BACKFILL_CHUNK) {
    const chunk = behind.slice(i, i + BACKFILL_CHUNK);
    const rowsMarked = await db
      .update(sessions)
      .set({ previewRequestedAt: now, previewRequestToken: token })
      .where(
        and(
          inArray(
            sessions.id,
            chunk.map((s) => s.id),
          ),
          or(
            isNull(sessions.previewRequestedAt),
            lte(sessions.previewRequestedAt, now - PREVIEW_REQUEST_COOLDOWN_MS),
          ),
        ),
      )
      .returning({ id: sessions.id });
    for (const { id } of rowsMarked) marked.add(id);
  }
  const messages = behind
    .filter((s) => marked.has(s.id))
    .map((s) =>
      sessionMessage(s.userId, { id: s.id, revision: s.uploadRevision, etag: s.trackEtag }),
    );
  if (messages.length === 0) return 0;
  if (env.POSTPROCESS) {
    try {
      await env.POSTPROCESS.sendBatch(messages.map((body) => ({ body })));
    } catch (error) {
      // Not queued: clear this request's marks, so the next list request tries again.
      const ids = messages.map((m) => m.sessionId);
      for (let i = 0; i < ids.length; i += BACKFILL_CHUNK) {
        await db
          .update(sessions)
          .set({ previewRequestedAt: null, previewRequestToken: null })
          .where(
            and(
              inArray(sessions.id, ids.slice(i, i + BACKFILL_CHUNK)),
              eq(sessions.previewRequestToken, token),
            ),
          );
      }
      throw error;
    }
  } else {
    await processInline(env, messages);
  }
  return messages.length;
}

/** The user's sessions with a track whose public data is behind their zones version. */
export async function staleSessions(
  db: Db,
  userId: string,
  after: string | undefined,
  limit: number,
) {
  return db
    .select({ id: sessions.id, revision: sessions.uploadRevision, etag: sessions.trackEtag })
    .from(sessions)
    .innerJoin(users, and(eq(users.id, sessions.userId), isNull(users.deletedAt)))
    .where(
      and(
        eq(sessions.userId, userId),
        isNull(sessions.deletedAt),
        isNotNull(sessions.trackKey),
        isNotNull(sessions.trackEtag),
        or(
          isNull(sessions.publicZonesVersion),
          ne(sessions.publicZonesVersion, users.zonesVersion),
        ),
        after === undefined ? undefined : gt(sessions.id, after),
      ),
    )
    .orderBy(asc(sessions.id))
    .limit(limit);
}

const sessionMessage = (
  userId: string,
  row: { id: string; revision: number; etag: string | null },
): SessionMessage => ({
  v: 1,
  sessionId: row.id,
  userId,
  revision: row.revision,
  etag: row.etag as string,
});

/**
 * A `user` message: queues a page of the user's sessions that are behind, then a
 * follow-up for the rest. Idempotent: a redelivery queues the same sessions again, which
 * ignore it once done. Throws (so the message retries) when a send fails.
 */
async function requeueUser(env: ProcessEnv, msg: UserMessage): Promise<void> {
  const queue = env.POSTPROCESS;
  if (!queue) throw new RetryLater("a user message needs the queue");
  const page = await staleSessions(drizzle(env.DB), msg.userId, msg.after, USER_PAGE);
  if (page.length > 0) {
    await queue.sendBatch(page.map((row) => ({ body: sessionMessage(msg.userId, row) })));
  }
  const last = page.at(-1);
  if (page.length === USER_PAGE && last) {
    await queue.send({ v: 1, kind: "user", userId: msg.userId, after: last.id });
  }
}

/** Queue handler: ack what is done or will never succeed, retry the rest with backoff. */
export async function handlePostprocessBatch(
  batch: MessageBatch<unknown>,
  env: Env,
  deps: ProcessDeps = {},
): Promise<void> {
  for (const message of batch.messages) {
    try {
      const outcome = await processMessage(env, message.body, deps);
      if (outcome === "invalid_message") {
        logFailure("postprocess_message_invalid");
      }
      message.ack();
    } catch (error) {
      if (!(error instanceof RetryLater)) {
        logFailure("postprocess_retry", error);
      }
      message.retry({ delaySeconds: retryDelaySeconds(message.attempts) });
    }
  }
}

/**
 * Sends messages to the POSTPROCESS queue. Throws when the queue rejects a send.
 *
 * Without the binding (previews, or a self-hosted copy without Queues) it processes them
 * after the response with waitUntil instead: one attempt, no retries, and a `user`
 * message covers at most INLINE_USER_LIMIT sessions, since a waitUntil gets about 30 s.
 * The others show no public data until their next upload or zone change.
 */
export async function enqueuePostprocess(
  env: ProcessEnv,
  ctx: Pick<ExecutionContext, "waitUntil">,
  messages: PostprocessMessage[],
): Promise<void> {
  if (messages.length === 0) return;
  const queue = env.POSTPROCESS;
  if (!queue) {
    ctx.waitUntil(processInline(env, messages));
    return;
  }
  for (let i = 0; i < messages.length; i += 100) {
    await queue.sendBatch(messages.slice(i, i + 100).map((body) => ({ body })));
  }
}

export async function processInline(env: ProcessEnv, messages: PostprocessMessage[]) {
  const db = drizzle(env.DB);
  for (const message of messages) {
    try {
      if (message.kind === "user") {
        const [user] = await db
          .select({ version: users.zonesVersion })
          .from(users)
          .where(and(eq(users.id, message.userId), isNull(users.deletedAt)));
        if (user) await refreshUserInline(env, message.userId, user.version);
      } else {
        await processSession(env, message);
      }
    } catch (error) {
      // A concurrent delivery holds the claim and does the work.
      if (!(error instanceof Claimed)) logFailure("postprocess_inline_failed", error);
    }
  }
}

/**
 * A zone change without a queue: reprocesses up to INLINE_USER_LIMIT sessions whose public
 * data is behind, each on its own, so one that another delivery holds (or that fails) never
 * stops the rest. Only when every one succeeded does it mark zone change `version` queued
 * (users.zones_queued_version, forward only, so an older refresh never moves a newer mark).
 * Anything else, a failed query included, leaves the change unmarked, and the scheduled
 * sweep or the next upload tries again; sessions done by then are skipped. Never throws.
 */
export async function refreshUserInline(
  env: ProcessEnv,
  userId: string,
  version: number,
): Promise<boolean> {
  const db = drizzle(env.DB);
  try {
    const page = await staleSessions(db, userId, undefined, INLINE_USER_LIMIT);
    let left = 0;
    for (const row of page) {
      try {
        await processSession(env, sessionMessage(userId, row));
      } catch (error) {
        left += 1;
        if (!(error instanceof Claimed)) logFailure("postprocess_inline_failed", error);
      }
    }
    if (left > 0) return false;
    await db
      .update(users)
      .set({ zonesQueuedVersion: version })
      .where(and(eq(users.id, userId), lt(users.zonesQueuedVersion, version)));
    return true;
  } catch (error) {
    logFailure("postprocess_inline_failed", error);
    return false;
  }
}

/**
 * Queues the user's reprocessing if a zone change has not been queued yet
 * (users.zones_queued_version behind zones_version), then records it. Throws when the
 * send fails, leaving the marker for the next zone change, upload or sweep.
 */
export async function ensureUserRequeued(
  env: ProcessEnv,
  ctx: Pick<ExecutionContext, "waitUntil">,
  userId: string,
): Promise<boolean> {
  const db = drizzle(env.DB);
  const [user] = await db
    .select({ version: users.zonesVersion, queued: users.zonesQueuedVersion })
    .from(users)
    .where(and(eq(users.id, userId), isNull(users.deletedAt)));
  if (!user || user.queued >= user.version) return false;
  if (!env.POSTPROCESS) {
    // Inline: the refresh marks the change itself, once every session went through.
    ctx.waitUntil(refreshUserInline(env, userId, user.version));
    return true;
  }
  await enqueuePostprocess(env, ctx, [{ v: 1, kind: "user", userId }]);
  // Only forward: a later zone change keeps the marker behind its own version.
  await db
    .update(users)
    .set({ zonesQueuedVersion: user.version })
    .where(and(eq(users.id, userId), lt(users.zonesQueuedVersion, user.version)));
  return true;
}

/** Users the scheduled sweep handles per run. */
export const SWEEP_USERS = 100;

/** Scheduled sweep: queues reprocessing for users whose zone change was never queued. */
export async function sweepPendingZoneChanges(
  env: ProcessEnv,
  ctx: Pick<ExecutionContext, "waitUntil">,
): Promise<number> {
  const pending = await drizzle(env.DB)
    .select({ id: users.id })
    .from(users)
    .where(and(lt(users.zonesQueuedVersion, users.zonesVersion), isNull(users.deletedAt)))
    .limit(SWEEP_USERS);
  let queued = 0;
  for (const { id } of pending) {
    try {
      if (await ensureUserRequeued(env, ctx, id)) queued += 1;
    } catch (error) {
      logFailure("postprocess_zone_change_queue_failed", error);
    }
  }
  return queued;
}
