import { z } from "@hono/zod-openapi";
import { and, asc, eq, gt, isNotNull, isNull, lt, ne, or, type SQL, sql } from "drizzle-orm";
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
// whole track, everyone else's cut with the zones like the public box, and both stamped with
// ROUTE_PREVIEW_VERSION. Sessions processed before previews existed, or at an older version,
// are queued again when a session list shows them (queuePreviewBackfill).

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
  publicPreviewJson: null,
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
  previewVersion: null,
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
  hooks?: { afterDerive?: () => Promise<void> };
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
  const key = attached?.key;
  if (!key) return "skipped_stale";
  const current = and(holding, eq(sessions.trackKey, key));

  for (let attempt = 0; ; attempt++) {
    const [row] = await db
      .select({
        processedEtag: sessions.processedEtag,
        publicZonesVersion: sessions.publicZonesVersion,
        previewVersion: sessions.previewVersion,
      })
      .from(sessions)
      .where(current);
    if (!row) return "skipped_stale";
    const owner = await loadZones(db, msg.userId);
    if (!owner) return "skipped_stale";
    // Done only when processed from this track, public data is at the current zones, and
    // the previews are at the current format.
    if (
      row.processedEtag === msg.etag &&
      publicIsCurrent(row, owner.version) &&
      row.previewVersion === ROUTE_PREVIEW_VERSION
    ) {
      return "skipped_done";
    }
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
        previewJson: previews?.owner ? JSON.stringify(previews.owner) : null,
        publicPreviewJson: previews?.shared ? JSON.stringify(previews.shared) : null,
        previewVersion: ROUTE_PREVIEW_VERSION,
        publicZonesVersion: owner.version,
      })
      .where(and(current, zonesStillAt(msg.userId, owner.version)))
      .returning({ id: sessions.id });
    if (written) return status === "done" ? "processed" : status;
    // Either the track changed (the next read returns stale) or the zones did: go again.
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

/**
 * Lazy backfill: queues the listed sessions whose track was processed before route previews
 * existed (or at an older ROUTE_PREVIEW_VERSION). Safe to repeat: each message reprocesses
 * the session only while its track and preview are still behind, and is otherwise dropped
 * before reading the track. Runs after the response; failures are logged, never surfaced.
 */
export function queuePreviewBackfill(
  env: ProcessEnv,
  ctx: Pick<ExecutionContext, "waitUntil">,
  rows: readonly Pick<
    Session,
    | "id"
    | "userId"
    | "uploadRevision"
    | "trackKey"
    | "trackEtag"
    | "processedEtag"
    | "postprocessStatus"
    | "previewVersion"
  >[],
): number {
  const limit = env.POSTPROCESS ? PREVIEW_BACKFILL_QUEUED : PREVIEW_BACKFILL_INLINE;
  const messages = rows
    .filter(
      (s) =>
        s.trackKey !== null &&
        s.trackEtag !== null &&
        s.processedEtag === s.trackEtag &&
        s.postprocessStatus === "done" &&
        s.previewVersion !== ROUTE_PREVIEW_VERSION,
    )
    .slice(0, limit)
    .map((s) =>
      sessionMessage(s.userId, { id: s.id, revision: s.uploadRevision, etag: s.trackEtag }),
    );
  if (messages.length > 0) {
    ctx.waitUntil(
      enqueuePostprocess(env, ctx, messages).catch((error: unknown) =>
        logFailure("postprocess_preview_backfill_failed", error),
      ),
    );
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
        const page = await staleSessions(db, message.userId, undefined, INLINE_USER_LIMIT);
        for (const row of page) await processSession(env, sessionMessage(message.userId, row));
      } else {
        await processSession(env, message);
      }
    } catch (error) {
      logFailure("postprocess_inline_failed", error);
    }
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
