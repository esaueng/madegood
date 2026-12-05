import { useEffect, useState } from "react";
import { pickCurrentSection } from "./current-section";

/**
 * pickCurrentSection, kept up to date on scroll, resize and hash changes. `rendered` is false
 * while the sections aren't on the page (loading, signed out).
 */
export function useCurrentSection(ids: string[], rendered: boolean): string | undefined {
  const [current, setCurrent] = useState<string | undefined>(ids[0]);
  const key = ids.join(" ");
  useEffect(() => {
    if (!rendered) return;
    const sectionIds = key.split(" ");
    let frame = 0;
    const update = () => {
      frame = 0;
      const sections = sectionIds.flatMap((id) => {
        const box = document.getElementById(id)?.getBoundingClientRect();
        return box ? [{ id, top: box.top, bottom: box.bottom }] : [];
      });
      const next = pickCurrentSection({
        sections,
        viewportHeight: window.innerHeight,
        atBottom: window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 2,
        hash: safeDecode(window.location.hash.slice(1)),
      });
      if (next) setCurrent(next);
    };
    const schedule = () => {
      if (!frame) frame = window.requestAnimationFrame(update);
    };
    update();
    window.addEventListener("scroll", schedule, { passive: true });
    window.addEventListener("resize", schedule);
    window.addEventListener("hashchange", schedule);
    return () => {
      if (frame) window.cancelAnimationFrame(frame);
      window.removeEventListener("scroll", schedule);
      window.removeEventListener("resize", schedule);
      window.removeEventListener("hashchange", schedule);
    };
  }, [key, rendered]);
  return current;
}

function safeDecode(fragment: string): string {
  try {
    return decodeURIComponent(fragment);
  } catch {
    return fragment;
  }
}
