import {
  Code,
  HeartPulse,
  Lock,
  Map as MapIcon,
  Smartphone,
  TriangleAlert,
  Watch,
} from "lucide-react";
import type * as React from "react";
import { DownloadButton, type DownloadState, downloadNote } from "@/components/download-button";
import {
  HERO_PHONE,
  HERO_WATCH,
  SEE_IT,
  ThemedScreenshot,
  WATCH_SIZE,
} from "@/components/themed-screenshot";
import { buttonVariants } from "@/components/ui/button";
import type { Metric } from "@/components/ui/metric-value";
import { SportBadge } from "@/components/ui/sport-badge";
import type { Sport } from "@/lib/domain";
import { SITE_CONTAINER } from "@/lib/layout";
import { cn } from "@/lib/utils";

// The landing page (/), Night Water: a brand-gradient hero that stays dark in both themes,
// then sections on the page background. The route sets `layout: "bleed"`, so each section
// puts SITE_CONTAINER around its own content.

const GITHUB_URL = "https://github.com/esaueng/madegood";

const sports: { sport: Sport; name: string; chips: [string, Metric][] }[] = [
  {
    sport: "sailing",
    name: "Sailing",
    chips: [
      ["Tacks and gybes", "time"],
      ["VMG", "speed"],
      ["Wind estimate", "distance"],
      ["Start countdown", "time"],
    ],
  },
  {
    sport: "windsurfing",
    name: "Windsurfing",
    chips: [
      ["2 s and 10 s bests", "speed"],
      ["5×10 s", "speed"],
      ["Nautical mile", "distance"],
      ["Alpha 500", "speed"],
    ],
  },
  {
    sport: "kayak",
    name: "Kayak, canoe and SUP",
    chips: [
      ["Stroke rate", "heart"],
      ["Stroke count", "time"],
      ["Distance per stroke", "distance"],
    ],
  },
  {
    sport: "motorboating",
    name: "Motorboating",
    chips: [
      ["Trip log in nm", "distance"],
      ["Engine time", "time"],
      ["Fuel estimate", "speed"],
    ],
  },
];

const CHIP_COLOR: Record<Metric, string> = {
  distance: "text-metric-distance",
  time: "text-metric-time",
  speed: "text-metric-speed",
  heart: "text-metric-heart",
};

const steps = [
  {
    icon: Watch,
    title: "Record on your wrist or phone",
    body: "Either device records alone. The watch hands each finished session to the iPhone.",
  },
  {
    icon: Smartphone,
    title: "Review on iPhone",
    body: "A map-first summary with speed colors, charts, replay and the numbers for your sport.",
  },
  {
    icon: MapIcon,
    title: "Replay here, if you want",
    body: "Turn on sync to see the same sessions on a big screen. They stay private to you.",
  },
];

const features = [
  {
    icon: Watch,
    title: "Apple Watch first",
    body: "Start from your wrist, see live numbers, mark a man-overboard position, and lock the screen against spray. The watch records on its own and hands the session to your phone.",
  },
  {
    icon: Smartphone,
    title: "iPhone on its own, too",
    body: "Record from the phone in a dry bag or at the helm, with a Live Activity on the Lock Screen. Review each session with a speed-colored map, charts, and replay.",
  },
  {
    icon: HeartPulse,
    title: "Apple Health",
    body: "Sessions can be saved to Apple Health as workouts with the route and heart rate. You choose per sport.",
  },
  {
    icon: Lock,
    title: "Private by default",
    body: "No account needed: you can record and review sessions on your devices without a connection. Sync is optional, and synced sessions are private: only you can see them.",
  },
  {
    icon: MapIcon,
    title: "Replay on the web",
    body: "Sign in on the web to browse and replay your sessions. On the iPhone, export any session as GPX.",
  },
  {
    icon: Code,
    title: "Open source",
    body: "Apache 2.0. The app, the algorithms, and this website are on GitHub, and you can run your own copy of the backend on Cloudflare.",
  },
];

/** The hero's colors stay dark in light mode too (the brand gradient), so they aren't tokens. */
const HERO_BAND =
  "relative isolate overflow-hidden bg-[radial-gradient(90%_70%_at_85%_0%,rgb(35_135_166/0.55),transparent_65%),linear-gradient(180deg,#0B5470_0%,#073A52_55%,#04243A_100%)] text-[#F4F5F2] [&_:focus-visible]:outline-white";
const HERO_PRIMARY = "bg-[#4AAED4] text-[#04243A] hover:brightness-110";
const HERO_SECONDARY =
  "border-white/35 bg-white/[0.08] text-white hover:bg-white/15 hover:text-white";

const sectionTitle = "text-[28px] font-extrabold leading-[1.15] tracking-[-0.025em] sm:text-[34px]";

function GitHubLink({ className }: { className?: string }) {
  return (
    <a
      href={GITHUB_URL}
      className={cn(buttonVariants({ variant: "secondary", size: "lg" }), className)}
    >
      <Code aria-hidden />
      View on GitHub
    </a>
  );
}

function Hero({ download }: { download: DownloadState }) {
  return (
    <section aria-labelledby="hero-title" className={HERO_BAND}>
      <div
        className={cn(
          SITE_CONTAINER,
          "grid items-center gap-10 pt-12 pb-28 lg:grid-cols-[1.05fr_0.95fr] lg:gap-12 lg:pt-20 lg:pb-32",
        )}
      >
        <div>
          <p className="inline-flex items-center gap-2 text-[13px] font-semibold uppercase leading-none tracking-[0.04em] text-[#BFE6F5]">
            <Watch className="size-4" aria-hidden />
            Apple Watch and iPhone
          </p>
          <h1
            id="hero-title"
            className="mt-[18px] mb-5 max-w-[12ch] text-[40px] font-extrabold leading-[1.02] tracking-[-0.035em] sm:text-[52px] lg:text-[64px]"
          >
            Track your time on the water.
          </h1>
          <p className="max-w-[34em] text-[17px] leading-[1.55] text-[#D5E7EF] sm:text-[19px]">
            MadeGood records sailing, windsurfing, paddling and motorboating on Apple Watch and
            iPhone, and turns each session into the numbers your sport cares about. Free, open
            source, and private by default.
          </p>
          {/* GitHub comes first and never moves: the download button appears after it once
              the config loads, so a tap during loading can't land on the wrong link. */}
          <div className="mt-8 flex flex-wrap gap-3">
            <GitHubLink className={HERO_SECONDARY} />
            <DownloadButton download={download} className={HERO_PRIMARY} />
          </div>
          <p
            className="mt-4 flex items-start gap-2 text-[15px] text-[#D5E7EF]"
            aria-live="polite"
            data-testid="hero-download-note"
          >
            {download === null && (
              <span className="mt-[7px] size-2 flex-none rounded-full bg-[#3CC2B1]" aria-hidden />
            )}
            {downloadNote(download, "hero")}
          </p>
        </div>
        <HeroDevices />
      </div>
      <svg
        className="absolute inset-x-0 -bottom-px block h-[56px] w-full sm:h-[90px]"
        viewBox="0 0 1440 90"
        preserveAspectRatio="none"
        aria-hidden="true"
        focusable="false"
      >
        {/* The logo's wave as the band's edge, in the page background of either theme. */}
        <path
          d="M0,58 C160,20 280,20 420,46 C560,72 640,84 760,62 C900,36 1000,8 1140,30 C1260,48 1360,66 1440,52 L1440,90 L0,90 Z"
          className="fill-background"
        />
      </svg>
    </section>
  );
}

function HeroDevices() {
  return (
    <div className="relative mx-auto h-[470px] w-[290px] sm:h-[560px] sm:w-[340px]">
      <div className="absolute top-0 right-0 w-[236px] rounded-[46px] bg-[#0A1118] p-[9px] shadow-[0_30px_80px_rgb(0_0_0/0.5),inset_0_0_0_1px_rgb(255_255_255/0.12)] sm:w-[280px]">
        <ThemedScreenshot shot={HERO_PHONE} priority className="rounded-[38px]" />
      </div>
      <div className="absolute -bottom-6 left-0 w-[124px] rounded-[40px] bg-[#0A1118] p-2.5 shadow-[0_20px_50px_rgb(0_0_0/0.55),inset_0_0_0_1px_rgb(255_255_255/0.14)] sm:-left-2 sm:w-[150px]">
        <img
          src={HERO_WATCH.src}
          alt={HERO_WATCH.alt}
          {...WATCH_SIZE}
          loading="eager"
          fetchPriority="high"
          decoding="async"
          className="block h-auto w-full rounded-[30px]"
        />
      </div>
    </div>
  );
}

function Section({
  id,
  title,
  intro,
  children,
}: {
  id: string;
  title: string;
  intro?: React.ReactNode;
  children: React.ReactNode;
}) {
  return (
    <section aria-labelledby={id} className="pt-14 sm:pt-[72px]">
      <div className="mb-7 gap-6 sm:flex sm:items-end sm:justify-between">
        <h2 id={id} className={sectionTitle}>
          {title}
        </h2>
        {intro && <p className="mt-2 max-w-[34em] text-muted-foreground sm:mt-0">{intro}</p>}
      </div>
      {children}
    </section>
  );
}

const card = "rounded-card border bg-card shadow-card";

function Sports() {
  return (
    <Section
      id="sports-title"
      title="Made for your sport"
      intro="Every session gets distance, Doppler speed with 2 s and 10 s bests, laps and heart rate. Each sport adds its own numbers."
    >
      <ul className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        {sports.map(({ sport, name, chips }) => (
          <li key={sport} className={cn(card, "p-[22px]")}>
            <SportBadge sport={sport} />
            <h3 className="mt-4 mb-3 text-lg font-semibold">{name}</h3>
            <ul className="flex flex-wrap gap-1.5">
              {chips.map(([label, metric]) => (
                <li
                  key={label}
                  className={cn(
                    "rounded-full border bg-muted px-2.5 py-[7px] text-[13px] font-semibold leading-none",
                    CHIP_COLOR[metric],
                  )}
                >
                  {label}
                </li>
              ))}
            </ul>
          </li>
        ))}
      </ul>
    </Section>
  );
}

function Flow() {
  return (
    <Section id="flow-title" title="From the water to your screen">
      <ol className="grid gap-4 md:grid-cols-3">
        {steps.map(({ icon: Icon, title, body }) => (
          <li key={title} className={cn(card, "p-6")}>
            <span className="mb-4 grid size-12 place-items-center rounded-[14px] bg-accent text-accent-foreground">
              <Icon className="size-6" aria-hidden />
            </span>
            <h3 className="mb-1.5 text-lg font-semibold">{title}</h3>
            <p className="text-muted-foreground">{body}</p>
          </li>
        ))}
      </ol>
    </Section>
  );
}

function SeeIt() {
  return (
    <Section
      id="shots-title"
      title="See it"
      intro={
        <span className="text-sm">
          Screens from the app's automated tests, recorded with a made-up demo session. They follow
          your light or dark setting.
        </span>
      }
    >
      {/* On phones the screenshots scroll sideways in this region, so it takes keyboard focus. */}
      <section
        aria-label="App screenshots"
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be focusable.
        tabIndex={0}
        className="-mx-4 overflow-x-auto px-4 pb-2 sm:mx-0 sm:overflow-visible sm:px-0 sm:pb-0"
      >
        <ul className="flex snap-x snap-mandatory gap-3.5 sm:grid sm:grid-cols-2 sm:gap-5 lg:grid-cols-4">
          {SEE_IT.map((shot) => (
            <li key={shot.name} className="flex-[0_0_62%] snap-start sm:flex-auto">
              <figure>
                <ThemedScreenshot shot={shot} className="rounded-[30px] border bg-muted" />
                <figcaption className="mt-2.5 text-center text-sm font-semibold">
                  {shot.caption}
                </figcaption>
              </figure>
            </li>
          ))}
        </ul>
      </section>
    </Section>
  );
}

function Features() {
  return (
    <Section id="features-title" title="What you get">
      <ul className="grid gap-4 md:grid-cols-2 lg:grid-cols-3">
        {features.map(({ icon: Icon, title, body }) => (
          <li key={title} className={cn(card, "p-[22px]")}>
            <Icon className="mb-3 size-6 text-accent-foreground" aria-hidden />
            <h3 className="mb-1.5 text-[17px] font-semibold">{title}</h3>
            <p className="text-sm text-muted-foreground">{body}</p>
          </li>
        ))}
      </ul>
    </Section>
  );
}

function GetMadeGood({ download }: { download: DownloadState }) {
  return (
    <section
      aria-labelledby="download-title"
      className={cn(
        card,
        "mt-14 grid items-center gap-6 p-6 sm:mt-[72px] sm:grid-cols-[auto_1fr] sm:p-8 lg:grid-cols-[auto_1fr_auto] lg:gap-7",
      )}
    >
      <img src="/favicon.svg" alt="" width={64} height={64} className="size-16 rounded-[18px]" />
      <div>
        <h2 id="download-title" className="text-[28px] font-extrabold tracking-[-0.02em]">
          Get MadeGood
        </h2>
        <p
          className="mt-1 max-w-[46em] text-muted-foreground"
          aria-live="polite"
          data-testid="card-download-note"
        >
          {downloadNote(download, "card")}
        </p>
      </div>
      {/* As in the hero: GitHub first, so it stays put when the download button arrives. */}
      <div className="flex flex-wrap gap-2.5 sm:col-span-2 lg:col-span-1">
        <a href={GITHUB_URL} className={buttonVariants({ variant: "secondary", size: "lg" })}>
          <Code aria-hidden />
          Source on GitHub
        </a>
        <DownloadButton download={download} />
      </div>
    </section>
  );
}

/** The landing page for a download state; routes/index.tsx reads it from the site config. */
export function HomePage({ download }: { download: DownloadState }) {
  return (
    <>
      <Hero download={download} />
      <div className={cn(SITE_CONTAINER, "pb-16")}>
        <Sports />
        <Flow />
        <SeeIt />
        <Features />
        <GetMadeGood download={download} />
        <p className="mt-5 flex items-start gap-2.5 rounded-[14px] bg-muted px-4 py-3.5 text-sm text-muted-foreground">
          <TriangleAlert className="mt-0.5 size-4 flex-none text-foreground" aria-hidden />
          <span>
            MadeGood is not for navigation. Its maps, routes and numbers are personal records, not
            certified measurements or nautical charts.
          </span>
        </p>
      </div>
    </>
  );
}
