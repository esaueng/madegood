import { useInfiniteQuery, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Download, Globe, LocateFixed, Trash2, TriangleAlert } from "lucide-react";
import { lazy, Suspense, useState } from "react";
import { AppleSignInButton } from "@/components/apple-sign-in-button";
import { Button, buttonVariants } from "@/components/ui/button";
import { VISIBILITY } from "@/components/visibility";
import type { Draft } from "@/components/zone-map";
import {
  ApiError,
  addZone,
  deleteZone,
  fetchLatestExport,
  fetchSharedSessions,
  fetchZones,
  type Me,
  type Session,
  startExport,
  type Units,
  updateMe,
  updateSession,
  type Visibility,
} from "@/lib/api";
import { meQueryKey, useDeleteAccount, useMe } from "@/lib/auth";
import { formatDate, sessionTitle } from "@/lib/format";
import { profileSettingsChanges } from "@/lib/profile-settings";
import { useSharingAvailable } from "@/lib/site-config";

const ZoneMap = lazy(() => import("@/components/zone-map"));

export const Route = createFileRoute("/settings")({
  component: Settings,
});

const UNIT_LABELS: Record<Units, string> = {
  nautical: "Nautical (kn, nm)",
  metric: "Metric (km/h, km)",
  imperial: "Imperial (mph, mi)",
};

function useSaveSettings(userId: string | undefined) {
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: (changes: Parameters<typeof updateMe>[1]) => {
      if (!userId) throw new Error("Sign in to change your settings.");
      return updateMe(userId, changes);
    },
    onSuccess: async (updated, changes) => {
      await queryClient.cancelQueries({ queryKey: meQueryKey, exact: true });
      queryClient.setQueryData<Me | null>(meQueryKey, (current) =>
        current?.id === updated.id ? updated : current,
      );
      if (changes.sharingEnabled !== undefined) {
        // Turning sharing off made sessions private and turned the profile off.
        void queryClient.invalidateQueries({ queryKey: ["sessions"] });
        void queryClient.invalidateQueries({ queryKey: ["session"] });
        void queryClient.invalidateQueries({ queryKey: ["profile"] });
      }
      if (
        changes.sharingEnabled !== undefined ||
        changes.publicProfileEnabled !== undefined ||
        changes.publicProfileDisplayName !== undefined ||
        changes.publicProfileUsername !== undefined
      ) {
        void queryClient.invalidateQueries({
          predicate: ({ queryKey }) => queryKey[0] === "session" && queryKey.length === 2,
        });
      }
    },
  });
}

type SettingsSave = ReturnType<typeof useSaveSettings>;

function Settings() {
  const { data: me, isPending, isFetching, isError } = useMe({ staleTime: 0 });
  const save = useSaveSettings(me?.id);
  const sharing = useSharingAvailable();
  const [deleted, setDeleted] = useState(false);
  if (deleted) {
    return (
      <section className="mx-auto max-w-sm py-16 text-center" role="status">
        <h1 className="text-2xl font-semibold">Account deleted</h1>
        <p className="mt-2 text-muted-foreground">
          Your MadeGood account and everything you uploaded to it are gone. Sessions on your iPhone
          and Apple Watch are still there.
        </p>
      </section>
    );
  }
  if (isPending) return <p className="py-16 text-muted-foreground">Loading…</p>;
  if (!me) {
    return (
      <section className="mx-auto max-w-sm py-16 text-center">
        <h1 className="text-2xl font-semibold">Settings</h1>
        <p className="mt-2 text-muted-foreground">Sign in to change your settings.</p>
        <AppleSignInButton next="/settings" className="mt-6" />
      </section>
    );
  }
  return (
    <div className="grid gap-10 py-6">
      <h1 className="text-2xl font-semibold">Settings</h1>
      {sharing && <Sharing me={me} save={save} />}
      {sharing && <PublicProfile me={me} save={save} showLink={!isFetching && !isError} />}
      <Preferences me={me} save={save} sharing={sharing} />
      <section>
        <h2 className="text-lg font-semibold">Heart rate zones</h2>
        <p className="mt-1 max-w-prose text-sm text-muted-foreground">
          Set your maximum heart rate and zone thresholds in MadeGood on iPhone under Settings →
          Heart Rate Zones. These settings apply to all sports and sync to your Apple Watch.
        </p>
      </section>
      <Zones sharing={sharing} />
      <ExportData />
      <DeleteAccount me={me} onDeleted={() => setDeleted(true)} />
    </div>
  );
}

function PublicProfile({ me, save, showLink }: { me: Me; save: SettingsSave; showLink: boolean }) {
  const profileKey = me.publicProfileKey;
  const profileError =
    save.isError &&
    (save.variables?.publicProfileEnabled !== undefined ||
      save.variables?.publicProfileDisplayName !== undefined ||
      save.variables?.publicProfileUsername !== undefined);
  return (
    <section className="grid gap-3">
      <h2 className="text-lg font-semibold">Public profile</h2>
      <p className="max-w-prose text-sm text-muted-foreground">
        When enabled, your profile shows your display name and public sessions once you have a
        public session. Turning it off hides the profile and its link. Each session keeps its own
        visibility.
      </p>
      <form
        key={me.id}
        className="grid gap-3 sm:max-w-md"
        onSubmit={(event) => {
          event.preventDefault();
          const fields = new FormData(event.currentTarget);
          const enable = event.nativeEvent.submitter?.getAttribute("value") === "enable";
          save.mutate(profileSettingsChanges(me, fields, enable));
        }}
      >
        <label className="grid gap-1 text-sm">
          <span className="font-medium">Public display name (optional)</span>
          <input
            key={me.publicProfileDisplayName}
            name="displayName"
            className="h-9 rounded-md border bg-background px-2"
            maxLength={50}
            defaultValue={me.publicProfileDisplayName ?? ""}
            disabled={save.isPending}
          />
        </label>
        <label className="grid gap-1 text-sm">
          <span className="font-medium">Username in profile URL (optional)</span>
          <input
            key={me.publicProfileUsername}
            name="username"
            className="h-9 rounded-md border bg-background px-2"
            autoCapitalize="none"
            spellCheck={false}
            maxLength={30}
            pattern="[A-Za-z0-9_]{3,30}"
            aria-describedby="profile-url-hint"
            defaultValue={me.publicProfileUsername ?? ""}
            disabled={save.isPending}
          />
        </label>
        <p id="profile-url-hint" className="text-sm text-muted-foreground">
          Leave blank for a random link. Use 3–30 letters, numbers, or underscores to put a username
          before the random ID. Your display name is never added automatically.
        </p>
        <div className="flex flex-wrap gap-2">
          <Button type="submit" variant="outline" disabled={save.isPending}>
            Save profile details
          </Button>
          {profileKey ? (
            <Button
              type="button"
              variant="outline"
              disabled={save.isPending}
              onClick={() => save.mutate({ publicProfileEnabled: false })}
            >
              Disable public profile
            </Button>
          ) : (
            <Button type="submit" value="enable" disabled={save.isPending || !me.sharingEnabled}>
              Enable public profile
            </Button>
          )}
        </div>
        {!me.sharingEnabled && !profileKey && (
          <p className="text-sm text-muted-foreground">Turn on sharing to enable your profile.</p>
        )}
      </form>
      <span className="text-sm text-muted-foreground" role="status">
        {profileKey ? "Public profile enabled" : "Public profile disabled"}
      </span>
      {showLink && profileKey && (
        <Link
          to="/u/$profileKey"
          params={{ profileKey }}
          className="inline-flex w-fit max-w-full items-center gap-1.5 truncate text-sm font-medium text-primary underline-offset-4 hover:underline"
        >
          <Globe className="size-3.5 shrink-0" aria-hidden />
          <span className="truncate">/u/{profileKey}</span>
        </Link>
      )}
      {profileError && (
        <p role="alert" className="text-sm text-destructive">
          {save.error instanceof ApiError && save.error.code === "handle_taken"
            ? "That username is unavailable. Try another one."
            : save.error instanceof ApiError && save.error.code === "account_mismatch"
              ? "Your signed-in account changed. Reload Settings before trying again."
              : "Could not save your public profile settings. Try again."}
        </p>
      )}
    </section>
  );
}

const SHARED_KEY = ["sessions", "shared"] as const;

/**
 * The account-wide sharing switch and every session others can see, each with a way to
 * stop sharing it. Turning sharing off makes all of them private on the server at once and
 * turns the public profile off.
 */
function Sharing({ me, save }: { me: Me; save: SettingsSave }) {
  const queryClient = useQueryClient();
  const shared = useInfiniteQuery({
    queryKey: SHARED_KEY,
    queryFn: ({ pageParam }) => fetchSharedSessions(pageParam),
    initialPageParam: null as string | null,
    getNextPageParam: (last) => last.nextCursor,
  });
  const unshare = useMutation({
    mutationFn: (id: string) => updateSession(id, { visibility: "private" }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ["sessions"] });
      void queryClient.invalidateQueries({ queryKey: ["session"] });
      void queryClient.invalidateQueries({ queryKey: ["profile"] });
    },
  });
  const sessions = shared.data?.pages.flatMap((page) => page.sessions) ?? [];
  const count = sessions.length;
  const more = shared.hasNextPage ? "+" : "";

  const setEnabled = (enabled: boolean) => {
    if (!enabled) {
      const what =
        count > 0
          ? `${count}${more} shared ${count === 1 && !more ? "session" : "sessions"} will become private right away, and their links will stop working.`
          : "New sessions will stay private.";
      const profile = me.publicProfileKey ? " Your public profile will be turned off." : "";
      if (!window.confirm(`Turn off sharing? ${what}${profile}`)) return;
    }
    save.mutate({ sharingEnabled: enabled });
  };

  return (
    <section className="grid gap-4" aria-labelledby="sharing-heading">
      <div>
        <h2 id="sharing-heading" className="text-lg font-semibold">
          Sharing
        </h2>
        <p className="mt-1 max-w-prose text-sm text-muted-foreground">
          Unlisted sessions can be opened by anyone with the link; public ones also appear on your
          profile. Turn sharing off to make every session private at once, turn your profile off,
          and keep it that way.
        </p>
      </div>
      <label className="flex w-fit items-center gap-3 text-sm font-medium">
        <input
          type="checkbox"
          role="switch"
          aria-checked={me.sharingEnabled}
          className="size-4 accent-primary"
          checked={me.sharingEnabled}
          disabled={save.isPending}
          onChange={(e) => setEnabled(e.target.checked)}
          data-testid="sharing-enabled"
        />
        Allow sharing
      </label>
      {save.isError && save.variables?.sharingEnabled !== undefined && (
        <p role="alert" className="text-sm text-destructive">
          Could not save. Try again.
        </p>
      )}
      <div className="grid gap-2">
        <h3 className="text-sm font-medium">Shared sessions</h3>
        {shared.isPending ? (
          <p className="text-sm text-muted-foreground">Loading…</p>
        ) : shared.isError ? (
          <p className="text-sm">Could not load your shared sessions.</p>
        ) : count === 0 ? (
          <p className="text-sm text-muted-foreground">
            Nothing is shared. Every session is private.
          </p>
        ) : (
          <ul className="grid gap-2">
            {sessions.map((session) => (
              <SharedRow
                key={session.id}
                session={session}
                busy={unshare.isPending && unshare.variables === session.id}
                onUnshare={() => unshare.mutate(session.id)}
              />
            ))}
          </ul>
        )}
        {shared.hasNextPage && (
          <Button
            variant="outline"
            size="sm"
            className="w-fit"
            disabled={shared.isFetchingNextPage}
            onClick={() => shared.fetchNextPage()}
          >
            {shared.isFetchingNextPage ? "Loading…" : "Show more"}
          </Button>
        )}
        {unshare.isError && (
          <p role="alert" className="text-sm text-destructive">
            Could not stop sharing. Try again.
          </p>
        )}
      </div>
    </section>
  );
}

function SharedRow({
  session,
  busy,
  onUnshare,
}: {
  session: Session;
  busy: boolean;
  onUnshare: () => void;
}) {
  const visibility = VISIBILITY[session.visibility];
  return (
    <li className="flex items-center justify-between gap-3 rounded-xl border bg-card p-3">
      <div className="min-w-0">
        <Link
          to="/s/$id"
          params={{ id: session.id }}
          className="block truncate text-sm font-medium underline-offset-4 hover:underline"
        >
          {sessionTitle(session)}
        </Link>
        <p className="flex items-center gap-1.5 text-xs text-muted-foreground">
          <visibility.icon className="size-3" aria-hidden />
          {visibility.label} · {formatDate(session.startedAt)}
        </p>
      </div>
      <Button variant="outline" size="sm" disabled={busy} onClick={onUnshare}>
        {busy ? "Saving…" : "Make private"}
      </Button>
    </li>
  );
}

function Preferences({ me, save, sharing }: { me: Me; save: SettingsSave; sharing: boolean }) {
  return (
    <section className="grid gap-4 sm:max-w-md">
      <label className="grid gap-1 text-sm">
        <span className="font-medium">Units</span>
        <select
          className="h-9 rounded-md border bg-background px-2"
          value={me.units}
          disabled={save.isPending}
          onChange={(e) => save.mutate({ units: e.target.value as Units })}
        >
          {(Object.keys(UNIT_LABELS) as Units[]).map((u) => (
            <option key={u} value={u}>
              {UNIT_LABELS[u]}
            </option>
          ))}
        </select>
      </label>
      {sharing && (
        <label className="grid gap-1 text-sm">
          <span className="font-medium">Visibility of new sessions</span>
          <select
            className="h-9 rounded-md border bg-background px-2"
            value={me.defaultVisibility}
            disabled={save.isPending}
            onChange={(e) => save.mutate({ defaultVisibility: e.target.value as Visibility })}
          >
            {(Object.keys(VISIBILITY) as Visibility[]).map((v) => (
              <option key={v} value={v} disabled={!me.sharingEnabled && v !== "private"}>
                {VISIBILITY[v].label}: {VISIBILITY[v].hint}
              </option>
            ))}
          </select>
          {!me.sharingEnabled && (
            <span className="text-muted-foreground">
              Sharing is off, so new sessions stay private.
            </span>
          )}
        </label>
      )}
      {save.isError &&
        (save.variables?.units !== undefined ||
          save.variables?.defaultVisibility !== undefined) && (
          <p role="alert" className="text-sm text-destructive">
            Could not save. Try again.
          </p>
        )}
    </section>
  );
}

const RADII = [100, 200, 500, 1000, 2000, 5000];

function Zones({ sharing }: { sharing: boolean }) {
  const queryClient = useQueryClient();
  const zones = useQuery({ queryKey: ["me", "zones"], queryFn: fetchZones });
  const [draft, setDraft] = useState<Draft | null>(null);
  const [locating, setLocating] = useState(false);
  const refresh = () => queryClient.invalidateQueries({ queryKey: ["me", "zones"] });
  const add = useMutation({
    mutationFn: addZone,
    onSuccess: () => {
      setDraft(null);
      refresh();
    },
  });
  const remove = useMutation({ mutationFn: deleteZone, onSuccess: refresh });
  const pick = (lat: number, lon: number) =>
    setDraft((d) => ({ lat, lon, radiusM: d?.radiusM ?? 500 }));

  return (
    <section className="grid gap-4">
      <div>
        <h2 className="text-lg font-semibold">Privacy zones</h2>
        <p className="mt-1 max-w-prose text-sm text-muted-foreground">
          {sharing
            ? "Hide the parts of your tracks near home or your usual launch spots. Anyone else who opens a shared or public session sees the track with these areas cut out. You always see your whole track."
            : "Mark places you want kept private, such as home or your usual launch spots. Your sessions are private: only you can see them, and you always see the whole track. Zones are saved with your account and included in your data export."}{" "}
          Click or tap the map, or use your location, to place a zone.
        </p>
      </div>
      <Suspense
        fallback={<div className="h-80 animate-pulse rounded-xl border bg-muted sm:h-96" />}
      >
        <ZoneMap zones={zones.data ?? []} draft={draft} onPick={pick} />
      </Suspense>
      <div className="flex flex-wrap items-center gap-3">
        <Button
          variant="outline"
          size="sm"
          disabled={locating || !("geolocation" in navigator)}
          onClick={() => {
            setLocating(true);
            navigator.geolocation.getCurrentPosition(
              (p) => {
                setLocating(false);
                pick(p.coords.latitude, p.coords.longitude);
              },
              () => setLocating(false),
              { enableHighAccuracy: false, timeout: 10_000 },
            );
          }}
        >
          <LocateFixed /> {locating ? "Locating…" : "Use my location"}
        </Button>
        {draft && (
          <>
            <label className="flex items-center gap-2 text-sm">
              Radius
              <select
                className="h-8 rounded-md border bg-background px-2"
                value={draft.radiusM}
                onChange={(e) => setDraft({ ...draft, radiusM: Number(e.target.value) })}
              >
                {RADII.map((r) => (
                  <option key={r} value={r}>
                    {r < 1000 ? `${r} m` : `${r / 1000} km`}
                  </option>
                ))}
              </select>
            </label>
            <Button size="sm" disabled={add.isPending} onClick={() => add.mutate(draft)}>
              Add zone
            </Button>
            <Button size="sm" variant="ghost" onClick={() => setDraft(null)}>
              Cancel
            </Button>
          </>
        )}
        {add.isError && <span className="text-sm text-destructive">{add.error.message}</span>}
      </div>
      {zones.data && zones.data.length > 0 ? (
        <ul className="grid gap-2">
          {zones.data.map((zone, i) => (
            <li
              key={zone.id}
              className="flex items-center justify-between rounded-xl border bg-card px-4 py-2 text-sm"
            >
              <span>
                Zone {i + 1} ·{" "}
                {zone.radiusM < 1000 ? `${zone.radiusM} m` : `${zone.radiusM / 1000} km`}
              </span>
              <Button
                size="sm"
                variant="ghost"
                aria-label={`Remove zone ${i + 1}`}
                disabled={remove.isPending}
                onClick={() => remove.mutate(zone.id)}
              >
                <Trash2 /> Remove
              </Button>
            </li>
          ))}
        </ul>
      ) : (
        zones.isSuccess && <p className="text-sm text-muted-foreground">No privacy zones yet.</p>
      )}
    </section>
  );
}

const formatBytes = (bytes: number) =>
  bytes < 1024 * 1024
    ? `${Math.max(1, Math.round(bytes / 1024))} KB`
    : `${(bytes / (1024 * 1024)).toFixed(1)} MB`;

const exportQueryKey = ["me", "export"] as const;

function ExportData() {
  const queryClient = useQueryClient();
  const latest = useQuery({
    queryKey: exportQueryKey,
    queryFn: fetchLatestExport,
    // Poll while it builds; afterwards now and then, which also keeps the session cookies
    // fresh for the plain download links.
    refetchInterval: (query) => {
      const status = query.state.data?.status;
      return status === "queued" || status === "building" ? 2_000 : 5 * 60_000;
    },
  });
  const start = useMutation({
    mutationFn: startExport,
    onSuccess: (job) => queryClient.setQueryData(exportQueryKey, job),
  });
  const job = latest.data ?? null;
  const running = job?.status === "queued" || job?.status === "building";
  const percent =
    job && job.progress.total > 0 ? Math.floor((100 * job.progress.done) / job.progress.total) : 0;
  const limited = start.error instanceof ApiError && start.error.status === 429;
  return (
    <section className="grid gap-3" aria-labelledby="export-data">
      <h2 id="export-data" className="text-lg font-semibold">
        Export your data
      </h2>
      <p className="max-w-prose text-sm text-muted-foreground">
        Get ZIP files with your profile, settings, privacy zones, every session's details and every
        track file as you uploaded it. Track files contain precise locations and times. Preparing a
        large account takes a few minutes; the files are kept for 7 days.
      </p>
      {running ? (
        <p className="text-sm" role="status" aria-live="polite">
          Preparing… {percent}%
        </p>
      ) : (
        <div>
          <Button variant="outline" disabled={start.isPending} onClick={() => start.mutate()}>
            <Download />{" "}
            {start.isPending
              ? "Starting…"
              : job?.status === "failed" || job?.status === "expired"
                ? "Start again"
                : job?.status === "ready"
                  ? "Export again"
                  : "Export all my data"}
          </Button>
        </div>
      )}
      {job?.status === "failed" && (
        <p className="text-sm text-destructive" role="alert">
          The last export could not be finished{job.error ? `: ${job.error}` : "."}
        </p>
      )}
      {job?.status === "expired" && (
        <p className="text-sm text-muted-foreground">The last export's files have expired.</p>
      )}
      {start.isError && (
        <p className="text-sm text-destructive" role="alert">
          {limited
            ? "You have started several exports today. Try again tomorrow."
            : "Could not start the export. Try again."}
        </p>
      )}
      {job?.status === "ready" && job.omitted > 0 && (
        <p className="text-sm text-amber-700 dark:text-amber-400" role="status">
          {job.omitted === 1 ? "1 item couldn't" : `${job.omitted} items couldn't`} be included —
          see errors.json in part 1.
        </p>
      )}
      {job?.status === "ready" && (
        <ol className="grid gap-2" aria-label="Export files">
          {job.parts.map((part) => (
            <li
              key={part.part}
              className="flex flex-wrap items-center justify-between gap-2 rounded-xl border bg-card px-4 py-2 text-sm"
            >
              <span>
                Part {part.part} of {job.parts.length}
                {part.part === 1 ? " (start here: list of all files)" : ""}
                <span className="text-muted-foreground"> · {formatBytes(part.bytes)}</span>
              </span>
              <a
                className={buttonVariants({ size: "sm", variant: "outline" })}
                href={`/api${part.url}`}
                download
              >
                <Download /> Download part {part.part}
              </a>
            </li>
          ))}
        </ol>
      )}
      {job?.status === "ready" && job.expiresAt && (
        <p className="text-xs text-muted-foreground">
          Available until {new Date(job.expiresAt).toLocaleDateString()}.
        </p>
      )}
    </section>
  );
}

function DeleteAccount({ me, onDeleted }: { me: Me; onDeleted: () => void }) {
  const deleteAccount = useDeleteAccount();
  const [confirming, setConfirming] = useState(false);
  // The account shown when the confirmation opened, never whoever is signed in by the time
  // the button is pressed (another tab may have switched accounts).
  const [confirmed, setConfirmed] = useState<Me | null>(null);
  const remove = useMutation({
    mutationFn: () => deleteAccount((confirmed ?? me).id),
    onSuccess: onDeleted,
  });
  const mismatch = remove.error instanceof ApiError && remove.error.status === 409;
  return (
    <section className="grid gap-3 border-t pt-8" aria-labelledby="delete-account">
      <h2 id="delete-account" className="text-lg font-semibold">
        Delete account
      </h2>
      {confirming ? (
        <div
          className="grid max-w-prose gap-3 rounded-xl border border-destructive/40 bg-destructive/5 p-4 text-sm"
          role="alertdialog"
          aria-labelledby="delete-account-confirm"
          aria-describedby="delete-account-details"
        >
          <p id="delete-account-confirm" className="flex items-center gap-2 font-medium">
            <TriangleAlert className="size-4 text-destructive" aria-hidden /> Delete the MadeGood
            account @{(confirmed ?? me).handle}?
          </p>
          <p id="delete-account-details" className="text-muted-foreground">
            This deletes every session you have uploaded, your privacy zones, your settings and your
            sign-in from MadeGood's servers. Sessions recorded on your iPhone and Apple Watch stay
            on those devices, and workouts in Apple Health are not affected. This can't be undone.
          </p>
          <div className="flex flex-wrap gap-2">
            <Button
              className="bg-red-600 text-white hover:bg-red-600/90"
              disabled={remove.isPending}
              onClick={() => remove.mutate()}
            >
              {remove.isPending ? "Deleting…" : "Delete my account"}
            </Button>
            <Button
              variant="outline"
              disabled={remove.isPending}
              onClick={() => {
                remove.reset();
                setConfirming(false);
                setConfirmed(null);
              }}
              autoFocus
            >
              Cancel
            </Button>
          </div>
          {remove.isError && (
            <p className="text-destructive" role="alert">
              {mismatch
                ? "You are now signed in to a different account. Reload the page and check which account to delete."
                : "Could not delete the account. Try again."}
            </p>
          )}
        </div>
      ) : (
        <>
          <p className="max-w-prose text-sm text-muted-foreground">
            Permanently delete your account and everything uploaded to it. Recordings on your
            devices are kept.
          </p>
          <div>
            <Button
              variant="outline"
              className="text-destructive"
              onClick={() => {
                setConfirmed(me);
                setConfirming(true);
              }}
            >
              <Trash2 /> Delete account…
            </Button>
          </div>
        </>
      )}
    </section>
  );
}
