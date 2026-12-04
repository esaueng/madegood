import { useCallback, useEffect, useState } from "react";

/**
 * Appearance: System (the default), Light or Dark, as in the app. The choice is saved in
 * localStorage and shown as `<html data-theme="light|dark">`; System removes the attribute
 * so `prefers-color-scheme` decides (styles.css). index.html applies a saved choice before
 * first paint with THEME_BOOT_SCRIPT, so a reload never flashes the other theme.
 */
export type ThemePreference = "system" | "light" | "dark";

export const THEME_PREFERENCES: readonly ThemePreference[] = ["system", "light", "dark"];
export const THEME_STORAGE_KEY = "madegood.theme";

/** What every reader and writer needs from localStorage, so tests can pass their own. */
type ThemeStorage = {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
};

/** localStorage, or null where reading it throws (blocked storage, some private modes). */
function defaultStorage(): ThemeStorage | null {
  try {
    return (globalThis as { localStorage?: ThemeStorage }).localStorage ?? null;
  } catch {
    return null;
  }
}

export const isThemePreference = (value: unknown): value is ThemePreference =>
  value === "system" || value === "light" || value === "dark";

/** The saved choice, or System when there is none, it is unreadable or storage is blocked. */
export function readThemePreference(
  storage: ThemeStorage | null = defaultStorage(),
): ThemePreference {
  try {
    const saved = storage?.getItem(THEME_STORAGE_KEY);
    return isThemePreference(saved) ? saved : "system";
  } catch {
    return "system";
  }
}

/** Saves a choice; System clears the key. Returns false when storage refused it. */
export function saveThemePreference(
  preference: ThemePreference,
  storage: ThemeStorage | null = defaultStorage(),
): boolean {
  try {
    if (!storage) return false;
    if (preference === "system") storage.removeItem(THEME_STORAGE_KEY);
    else storage.setItem(THEME_STORAGE_KEY, preference);
    return true;
  } catch {
    return false;
  }
}

/** What applyThemePreference needs from `<html>`. */
type ThemeRoot = { dataset: Record<string, string | undefined> };

/** Sets or clears `data-theme` on the root element. */
export function applyThemePreference(
  preference: ThemePreference,
  root: ThemeRoot | undefined = (globalThis as { document?: { documentElement: ThemeRoot } })
    .document?.documentElement,
) {
  if (!root) return;
  if (preference === "system") delete root.dataset.theme;
  else root.dataset.theme = preference;
}

/**
 * The inline script in index.html, before any stylesheet or module: the same rule as
 * readThemePreference and applyThemePreference, without imports. A test keeps the two equal.
 */
export const THEME_BOOT_SCRIPT = `try{const t=localStorage.getItem("${THEME_STORAGE_KEY}");if(t==="light"||t==="dark")document.documentElement.dataset.theme=t}catch{}`;

const listeners = new Set<(preference: ThemePreference) => void>();

/** The window's storage events, typed here so tests compiled without the DOM library build. */
type StorageEvents = {
  addEventListener(type: "storage", listener: (event: { key: string | null }) => void): void;
  removeEventListener(type: "storage", listener: (event: { key: string | null }) => void): void;
};

/**
 * The current choice and a setter that saves and applies it. Every switch on the page stays in
 * step, and a change in another tab follows here too.
 */
export function useThemePreference(): [ThemePreference, (preference: ThemePreference) => void] {
  const [preference, setPreference] = useState<ThemePreference>(() => readThemePreference());

  useEffect(() => {
    listeners.add(setPreference);
    const onStorage = (event: { key: string | null }) => {
      if (event.key !== THEME_STORAGE_KEY && event.key !== null) return;
      const next = readThemePreference();
      applyThemePreference(next);
      setPreference(next);
    };
    const events = globalThis as unknown as StorageEvents;
    events.addEventListener("storage", onStorage);
    return () => {
      listeners.delete(setPreference);
      events.removeEventListener("storage", onStorage);
    };
  }, []);

  const choose = useCallback((next: ThemePreference) => {
    saveThemePreference(next);
    applyThemePreference(next);
    for (const listener of listeners) listener(next);
  }, []);

  return [preference, choose];
}

/** The theme a page actually shows: the person's choice, or the system's for System. */
export type ResolvedTheme = "light" | "dark";

export function resolveTheme(preference: ThemePreference, systemDark: boolean): ResolvedTheme {
  if (preference === "system") return systemDark ? "dark" : "light";
  return preference;
}

/** The system query, typed here so tests compiled without the DOM library build. */
type SchemeQuery = {
  matches: boolean;
  addEventListener(type: "change", listener: () => void): void;
  removeEventListener(type: "change", listener: () => void): void;
};

function systemDarkQuery(): SchemeQuery | null {
  const { matchMedia } = globalThis as { matchMedia?: (query: string) => SchemeQuery };
  return matchMedia ? matchMedia("(prefers-color-scheme: dark)") : null;
}

/**
 * The choice applied to the page now: `<html data-theme>`, which every switch sets even when
 * storage refuses to save it. Storage alone would say System after a blocked save.
 */
export function appliedThemePreference(
  root: ThemeRoot | undefined = (globalThis as { document?: { documentElement: ThemeRoot } })
    .document?.documentElement,
): ThemePreference {
  const theme = root?.dataset.theme;
  return theme === "light" || theme === "dark" ? theme : "system";
}

/**
 * The theme showing now: Light or Dark as applied, or the system setting under System. For
 * what CSS can't reach, such as map paint colors or which screenshot file to load; styles
 * keep using `dark:`.
 */
export function useResolvedTheme(): ResolvedTheme {
  // Re-renders on every choice, in this tab or another; the page's attribute is the answer.
  useThemePreference();
  const preference = appliedThemePreference();
  const [systemDark, setSystemDark] = useState(() => systemDarkQuery()?.matches ?? false);
  useEffect(() => {
    const query = systemDarkQuery();
    if (!query) return;
    const update = () => setSystemDark(query.matches);
    update();
    query.addEventListener("change", update);
    return () => query.removeEventListener("change", update);
  }, []);
  return resolveTheme(preference, systemDark);
}

/** Whether the page is dark now (see useResolvedTheme). */
export function useDarkTheme(): boolean {
  return useResolvedTheme() === "dark";
}
