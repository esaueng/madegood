import { useInfiniteQuery, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Download, Globe, LogOut, Trash2, TriangleAlert } from "lucide-react";
import { lazy, Suspense, useState } from "react";
import { AppleSignInButton } from "@/components/apple-sign-in-button";
import {
  ErrorText,
  RowText,
  SettingsGroup,
  SettingsNav,
  SettingsRow,
  settingsSections,
} from "@/components/settings/settings-layout";
import { useCurrentSection } from "@/components/settings/use-current-section";
import {
  draftAt,
  type MapCenter,
  ROW_BUTTON,
  ZoneActions,
} from "@/components/settings/zone-actions";
import { Button, buttonVariants } from "@/components/ui/button";
import { Segmented } from "@/components/ui/segmented";
import { ThemeSwitch } from "@/components/ui/theme-switch";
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
import { meQueryKey, useDeleteAccount, useMe, useSignOut } from "@/lib/auth";
import { formatDate, sessionTitle } from "@/lib/format";
import { privacyZonesIntro } from "@/lib/privacy-zones-copy";
import { profileSettingsChanges } from "@/lib/profile-settings";
import { useSharingAvailable, useSiteConfig } from "@/lib/site-config";
import { cn } from "@/lib/utils";

const ZoneMap = lazy(() => import("@/components/zone-map"));

export const Route = createFileRoute("/settings")({
  component: Settings,
  staticData: { layout: "wide" },
});

const UNIT_OPTIONS: readonly { value: Units; label: string }[] = [
  { value: "nautical", label: "Nautical" },
  { value: "metric", label: "Metric" },
  { value: "imperial", label: "Imperial" },
];

/** Form fields in Settings: 44 px tall on phones, 36 px from `sm` up. */
const FIELD = "h-11 rounded-[10px] border bg-background px-3 sm:h-9";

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
  const siteConfig = useSiteConfig();
  const [deleted, setDeleted] = useState(false);
  const sections = settingsSections({ sharing });
  const current = useCurrentSection(
    sections.map((section) => section.id),
    Boolean(me) && !deleted,
  );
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
    <div className="py-6 sm:py-8">
      <h1 className="text-3xl font-extrabold tracking-[-0.01em] sm:text-[34px] sm:leading-tight">
        Settings
      </h1>
      <div className="mt-5 grid grid-cols-[minmax(0,1fr)] items-start gap-6 lg:mt-8 lg:grid-cols-[220px_minmax(0,1fr)] lg:gap-10">
        <SettingsNav sections={sections} current={current} />
        <div className="grid min-w-0 max-w-[760px] grid-cols-[minmax(0,1fr)] gap-7">
          <AccountGroup me={me} />
          {sharing && <Sharing me={me} save={save} />}
          {sharing && <PublicProfile me={me} save={save} showLink={!isFetching && !isError} />}
          <UnitsGroup me={me} save={save} />
          <SettingsGroup id="appearance" title="Appearance">
            <SettingsRow>
              <RowText
                label="Theme"
                description="Follow your device, or always use light or dark. Saved in this browser."
              />
              <ThemeSwitch
                variant="labelled"
                className="w-full sm:w-auto"
                itemClassName="px-2 sm:px-3.5"
              />
            </SettingsRow>
          </SettingsGroup>
          <Zones sharingSetting={siteConfig.isError ? undefined : siteConfig.data?.sharing} />
          <SettingsGroup id="heart-rate" title="Heart rate zones">
            <SettingsRow>
              <p className="text-sm text-muted-foreground">
                Set your maximum heart rate and zone thresholds in MadeGood on iPhone under Settings
                → Heart Rate Zones. These settings apply to all sports and sync to your Apple Watch.
              </p>
            </SettingsRow>
          </SettingsGroup>
          <ExportData />
          <DeleteAccount me={me} onDeleted={() => setDeleted(true)} />
        </div>
      </div>
    </div>
  );
}

function AccountGroup({ me }: { me: Me }) {
  const signOut = useSignOut();
  const navigate = useNavigate();
  const name = me.displayName ?? `@${me.handle}`;
  return (
    <SettingsGroup id="account" title="Account">
      <SettingsRow>
        <div className="flex min-w-0 items-center gap-3.5">
          <span
            aria-hidden
            className="grid size-12 shrink-0 place-items-center rounded-full bg-accent text-lg font-bold text-accent-foreground"
          >
            {(me.displayName ?? me.handle).slice(0, 1).toUpperCase()}
          </span>
          <RowText
            label={<span className="block truncate">{name}</span>}
            description="Signed in with Apple"
          />
        </div>
        <Button
          variant="secondary"
          className={ROW_BUTTON}
          onClick={async () => {
            await signOut();
            await navigate({ to: "/" });
          }}
        >
          <LogOut aria-hidden /> Sign out
        </Button>
      </SettingsRow>
    </SettingsGroup>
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
    <SettingsGroup id="public-profile" title="Public profile">
      <SettingsRow stack>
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
              className={FIELD}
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
              className={FIELD}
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
            Leave blank for a random link. Use 3–30 letters, numbers, or underscores to put a
            username before the random ID. Your display name is never added automatically.
          </p>
          <div className="flex flex-wrap gap-2">
            <Button
              type="submit"
              variant="secondary"
              className={ROW_BUTTON}
              disabled={save.isPending}
            >
              Save profile details
            </Button>
            {profileKey ? (
              <Button
                type="button"
                variant="secondary"
                className={ROW_BUTTON}
                disabled={save.isPending}
                onClick={() => save.mutate({ publicProfileEnabled: false })}
              >
                Disable public profile
              </Button>
            ) : (
              <Button
                type="submit"
                value="enable"
                className={ROW_BUTTON}
                disabled={save.isPending || !me.sharingEnabled}
              >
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
          <ErrorText>
            {save.error instanceof ApiError && save.error.code === "handle_taken"
              ? "That username is unavailable. Try another one."
              : save.error instanceof ApiError && save.error.code === "account_mismatch"
                ? "Your signed-in account changed. Reload Settings before trying again."
                : "Could not save your public profile settings. Try again."}
          </ErrorText>
        )}
      </SettingsRow>
    </SettingsGroup>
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
    <SettingsGroup id="sharing" title="Sharing">
      <SettingsRow stack>
        <div>
          <p className="max-w-prose text-sm text-muted-foreground">
            Unlisted sessions can be opened by anyone with the link; public ones also appear on your
            profile. Turn sharing off to make every session private at once, turn your profile off,
            and keep it that way.
          </p>
        </div>
        <label className="flex min-h-11 w-fit items-center gap-3 font-semibold sm:min-h-9">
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
          <ErrorText>Could not save. Try again.</ErrorText>
        )}
      </SettingsRow>
      <DefaultVisibility me={me} save={save} />
      <SettingsRow stack>
        <h3 className="font-semibold">Shared sessions</h3>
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
            variant="secondary"
            className={cn("w-fit", ROW_BUTTON)}
            disabled={shared.isFetchingNextPage}
            onClick={() => shared.fetchNextPage()}
          >
            {shared.isFetchingNextPage ? "Loading…" : "Show more"}
          </Button>
        )}
        {unshare.isError && <ErrorText>Could not stop sharing. Try again.</ErrorText>}
      </SettingsRow>
    </SettingsGroup>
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
    <li className="flex items-center justify-between gap-3 rounded-xl border bg-muted/50 p-3">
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
      <Button variant="secondary" className={ROW_BUTTON} disabled={busy} onClick={onUnshare}>
        {busy ? "Saving…" : "Make private"}
      </Button>
    </li>
  );
}

function UnitsGroup({ me, save }: { me: Me; save: SettingsSave }) {
  return (
    <SettingsGroup id="units" title="Units">
      <SettingsRow>
        <RowText
          label="Distance and speed"
          description="Nautical: kn, nm · Metric: km/h, km · Imperial: mph, mi"
        />
        <Segmented
          label="Units"
          value={me.units}
          options={UNIT_OPTIONS.map((o) => ({ ...o, disabled: save.isPending }))}
          onChange={(units) => save.mutate({ units })}
          fill
          className="w-full sm:w-auto"
          itemClassName="px-2 sm:px-3.5"
        />
        {save.isError && save.variables?.units !== undefined && (
          <ErrorText className="basis-full">Could not save. Try again.</ErrorText>
        )}
      </SettingsRow>
    </SettingsGroup>
  );
}

/** Visibility of new sessions; only shown while sharing is available. */
function DefaultVisibility({ me, save }: { me: Me; save: SettingsSave }) {
  return (
    <SettingsRow stack>
      <label className="grid gap-1.5 sm:max-w-md">
        <span className="font-semibold">Visibility of new sessions</span>
        <select
          className={FIELD}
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
          <span className="text-sm text-muted-foreground">
            Sharing is off, so new sessions stay private.
          </span>
        )}
      </label>
      {save.isError && save.variables?.defaultVisibility !== undefined && (
        <ErrorText>Could not save. Try again.</ErrorText>
      )}
    </SettingsRow>
  );
}

const RADII = [100, 200, 500, 1000, 2000, 5000];

const formatRadius = (radiusM: number) =>
  radiusM < 1000 ? `${radiusM} m` : `${radiusM / 1000} km`;

function Zones({ sharingSetting }: { sharingSetting: boolean | undefined }) {
  const queryClient = useQueryClient();
  const zones = useQuery({ queryKey: ["me", "zones"], queryFn: fetchZones });
  const [draft, setDraft] = useState<Draft | null>(null);
  const [locating, setLocating] = useState(false);
  const [center, setCenter] = useState<MapCenter | null>(null);
  const refresh = () => queryClient.invalidateQueries({ queryKey: ["me", "zones"] });
  const add = useMutation({
    mutationFn: addZone,
    onSuccess: () => {
      setDraft(null);
      refresh();
    },
  });
  const remove = useMutation({ mutationFn: deleteZone, onSuccess: refresh });
  const pick = (lat: number, lon: number) => setDraft((d) => draftAt({ lat, lon }, d));

  return (
    <SettingsGroup id="zones" title="Privacy zones">
      <Suspense fallback={<div className="h-72 animate-pulse border-b bg-muted sm:h-80" />}>
        <ZoneMap zones={zones.data ?? []} draft={draft} onPick={pick} onCenterChange={setCenter} />
      </Suspense>
      <SettingsRow>
        <p className="text-sm text-muted-foreground">{privacyZonesIntro(sharingSetting)}</p>
      </SettingsRow>
      {draft && (
        <SettingsRow className="bg-accent/60">
          <RowText
            label="New zone"
            description="Shown solid on the map. Pick a radius, then add it."
          />
          <div className="flex flex-wrap items-center gap-2">
            <label className="flex items-center gap-2 text-sm font-semibold">
              Radius
              <select
                className={FIELD}
                value={draft.radiusM}
                onChange={(e) => setDraft({ ...draft, radiusM: Number(e.target.value) })}
              >
                {RADII.map((r) => (
                  <option key={r} value={r}>
                    {formatRadius(r)}
                  </option>
                ))}
              </select>
            </label>
            <Button
              className={ROW_BUTTON}
              disabled={add.isPending}
              onClick={() => add.mutate(draft)}
            >
              Add zone
            </Button>
            <Button variant="ghost" className={ROW_BUTTON} onClick={() => setDraft(null)}>
              Cancel
            </Button>
          </div>
          {add.isError && <ErrorText className="basis-full">{add.error.message}</ErrorText>}
        </SettingsRow>
      )}
      {zones.data && zones.data.length > 0 ? (
        <ul aria-label="Saved privacy zones" className="divide-y border-t">
          {zones.data.map((zone, i) => (
            <li key={zone.id}>
              <SettingsRow>
                <RowText
                  label={`Zone ${i + 1}`}
                  description={`${formatRadius(zone.radiusM)} radius`}
                />
                <Button
                  variant="destructive"
                  className={ROW_BUTTON}
                  aria-label={`Remove zone ${i + 1}`}
                  disabled={remove.isPending}
                  onClick={() => remove.mutate(zone.id)}
                >
                  <Trash2 aria-hidden /> Remove
                </Button>
              </SettingsRow>
            </li>
          ))}
        </ul>
      ) : (
        zones.isSuccess && (
          <SettingsRow>
            <p className="text-sm text-muted-foreground">No privacy zones yet.</p>
          </SettingsRow>
        )
      )}
      <SettingsRow>
        <ZoneActions
          center={center}
          locating={locating}
          canLocate={typeof navigator !== "undefined" && "geolocation" in navigator}
          onAddAtCenter={(c) => pick(c.lat, c.lon)}
          onLocate={() => {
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
        />
      </SettingsRow>
    </SettingsGroup>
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
    <SettingsGroup id="data" title="Your data">
      <SettingsRow>
        <RowText
          label="Export everything"
          description="Get ZIP files with your profile, settings, privacy zones, every session's details and every track file as you uploaded it. Track files contain precise locations and times. Preparing a large account takes a few minutes; the files are kept for 7 days."
        />
        {running ? (
          <p className="text-sm font-semibold" role="status" aria-live="polite">
            Preparing… {percent}%
          </p>
        ) : (
          <Button
            variant="secondary"
            className={ROW_BUTTON}
            disabled={start.isPending}
            onClick={() => start.mutate()}
          >
            <Download aria-hidden />{" "}
            {start.isPending
              ? "Starting…"
              : job?.status === "failed" || job?.status === "expired"
                ? "Start again"
                : job?.status === "ready"
                  ? "Export again"
                  : "Export all my data"}
          </Button>
        )}
        {job?.status === "failed" && (
          <ErrorText className="basis-full">
            The last export could not be finished{job.error ? `: ${job.error}` : "."}
          </ErrorText>
        )}
        {job?.status === "expired" && (
          <p className="basis-full text-sm text-muted-foreground">
            The last export's files have expired.
          </p>
        )}
        {start.isError && (
          <ErrorText className="basis-full">
            {limited
              ? "You have started several exports today. Try again tomorrow."
              : "Could not start the export. Try again."}
          </ErrorText>
        )}
      </SettingsRow>
      {job?.status === "ready" && (
        <SettingsRow stack>
          <RowText
            label="Last export ready"
            description={
              job.expiresAt
                ? `Available until ${new Date(job.expiresAt).toLocaleDateString()}.`
                : undefined
            }
          />
          {job.omitted > 0 && (
            <p className="text-sm text-amber-700 dark:text-amber-400" role="status">
              {job.omitted === 1 ? "1 item couldn't" : `${job.omitted} items couldn't`} be included
              — see errors.json in part 1.
            </p>
          )}
          <ol className="grid gap-2" aria-label="Export files">
            {job.parts.map((part) => (
              <li
                key={part.part}
                className="flex flex-wrap items-center justify-between gap-2 rounded-xl border bg-muted/50 px-4 py-2 text-sm"
              >
                <span>
                  Part {part.part} of {job.parts.length}
                  {part.part === 1 ? " (start here: list of all files)" : ""}
                  <span className="text-muted-foreground"> · {formatBytes(part.bytes)}</span>
                </span>
                <a
                  className={cn(buttonVariants({ variant: "secondary" }), ROW_BUTTON)}
                  href={`/api${part.url}`}
                  download
                >
                  <Download aria-hidden /> Download part {part.part}
                </a>
              </li>
            ))}
          </ol>
        </SettingsRow>
      )}
    </SettingsGroup>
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
    <SettingsGroup id="delete" title="Delete account" danger>
      {confirming ? (
        <div
          className="grid gap-3 bg-destructive-soft px-4 py-4 text-sm sm:px-5"
          role="alertdialog"
          aria-labelledby="delete-account-confirm"
          aria-describedby="delete-account-details"
        >
          <p
            id="delete-account-confirm"
            className="flex items-center gap-2 text-base font-semibold"
          >
            <TriangleAlert className="size-4 shrink-0 text-destructive" aria-hidden /> Delete the
            MadeGood account @{(confirmed ?? me).handle}?
          </p>
          <p id="delete-account-details" className="text-muted-foreground">
            This deletes every session you have uploaded, your privacy zones, your settings and your
            sign-in from MadeGood's servers. Sessions recorded on your iPhone and Apple Watch stay
            on those devices, and workouts in Apple Health are not affected. This can't be undone.
          </p>
          <div className="flex flex-wrap gap-2">
            <Button
              variant="destructive"
              className="border-destructive"
              disabled={remove.isPending}
              onClick={() => remove.mutate()}
            >
              {remove.isPending ? "Deleting…" : "Delete my account"}
            </Button>
            <Button
              variant="secondary"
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
            <ErrorText>
              {mismatch
                ? "You are now signed in to a different account. Reload the page and check which account to delete."
                : "Could not delete the account. Try again."}
            </ErrorText>
          )}
        </div>
      ) : (
        <SettingsRow>
          <RowText description="Permanently delete your account and everything uploaded to it. Recordings on your devices are kept." />
          <Button
            variant="destructive"
            onClick={() => {
              setConfirmed(me);
              setConfirming(true);
            }}
          >
            <Trash2 aria-hidden /> Delete account…
          </Button>
        </SettingsRow>
      )}
    </SettingsGroup>
  );
}
