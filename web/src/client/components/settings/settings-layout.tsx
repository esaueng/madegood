import type * as React from "react";
import { cn } from "@/lib/utils";

/**
 * Settings in Night Water: iOS-style grouped inset sections with uppercase captions, and a
 * section nav that is sticky beside them on desktop and a row of chips above them on phones.
 */

export type SettingsSection = { id: string; label: string };

/** The sections in page order. Sharing and Public profile only appear while sharing is on. */
export function settingsSections({ sharing }: { sharing: boolean }): SettingsSection[] {
  return [
    { id: "account", label: "Account" },
    ...(sharing
      ? [
          { id: "sharing", label: "Sharing" },
          { id: "public-profile", label: "Public profile" },
        ]
      : []),
    { id: "units", label: "Units" },
    { id: "appearance", label: "Appearance" },
    { id: "zones", label: "Privacy zones" },
    { id: "heart-rate", label: "Heart rate" },
    { id: "export-data", label: "Your data" },
    { id: "delete-account", label: "Delete account" },
  ];
}

/**
 * The nav sits 24 px below the sticky 60 px top bar (TOP_BAR_HEIGHT); the targets themselves
 * clear the bar through `scroll-padding-top` on `html` (styles.css).
 */
export const SETTINGS_NAV_STICKY = "lg:sticky lg:top-[84px]";

/** `current` is the section in view (see useCurrentSection), marked with `aria-current`. */
export function SettingsNav({
  sections,
  current,
}: {
  sections: SettingsSection[];
  current: string | undefined;
}) {
  return (
    <nav
      aria-label="Settings sections"
      className={cn(
        // Phones: one row of chips that scrolls sideways inside itself, never the page.
        "-mx-4 flex gap-1.5 overflow-x-auto px-4 pb-1 sm:-mx-6 sm:px-6",
        // Desktop: a column beside the sections.
        "lg:mx-0 lg:grid lg:gap-0.5 lg:overflow-visible lg:px-0 lg:pb-0",
        SETTINGS_NAV_STICKY,
      )}
    >
      {sections.map((section) => (
        <a
          key={section.id}
          href={`#${section.id}`}
          aria-current={current === section.id ? "true" : undefined}
          className={cn(
            "inline-flex min-h-11 shrink-0 items-center whitespace-nowrap rounded-full px-3.5 text-[15px] max-lg:border font-semibold text-muted-foreground transition-colors hover:text-foreground",
            "lg:min-h-10 lg:rounded-[10px] lg:px-3",
            "aria-[current=true]:border-transparent aria-[current=true]:bg-accent aria-[current=true]:text-foreground",
          )}
        >
          {section.label}
        </a>
      ))}
    </nav>
  );
}

/**
 * One group: an uppercase caption over an inset card. The caption is the section's heading,
 * and the section is the nav's anchor target.
 */
export function SettingsGroup({
  id,
  title,
  danger = false,
  children,
  className,
}: {
  id: string;
  title: string;
  /** Delete account: the caption in the destructive color. */
  danger?: boolean;
  children?: React.ReactNode;
  className?: string;
}) {
  const headingId = `${id}-heading`;
  return (
    <section id={id} aria-labelledby={headingId}>
      <h2
        id={headingId}
        className={cn(
          "mb-2 ml-1 text-[13px] font-semibold uppercase tracking-[0.04em]",
          danger ? "text-destructive" : "text-muted-foreground",
        )}
      >
        {title}
      </h2>
      <div className={cn("overflow-hidden rounded-[20px] border bg-card", className)}>
        {children}
      </div>
    </section>
  );
}

/**
 * A row inside a group, divided from the one above by a hairline: text on the leading side and
 * a control on the trailing one (wrapping under it when narrow), or a `stack` of blocks.
 */
export function SettingsRow({
  stack = false,
  children,
  className,
}: {
  stack?: boolean;
  children: React.ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cn(
        "border-t px-4 py-3.5 first:border-t-0 sm:px-5 sm:py-4",
        stack ? "grid gap-3" : "flex flex-wrap items-center justify-between gap-x-4 gap-y-3",
        className,
      )}
    >
      {children}
    </div>
  );
}

/** A row's title and its muted description. */
export function RowText({
  label,
  description,
  className,
}: {
  label?: React.ReactNode;
  description?: React.ReactNode;
  className?: string;
}) {
  return (
    <div className={cn("min-w-0 max-w-[46ch] flex-1 basis-40", className)}>
      {label && <p className="font-semibold">{label}</p>}
      {description && <p className="text-sm text-muted-foreground">{description}</p>}
    </div>
  );
}

/** The one style for errors in Settings: the destructive token, announced as an alert. */
export const SETTINGS_ERROR = "text-sm font-medium text-destructive";

export function ErrorText({
  children,
  className,
}: {
  children: React.ReactNode;
  className?: string;
}) {
  return (
    <p role="alert" className={cn(SETTINGS_ERROR, className)}>
      {children}
    </p>
  );
}
