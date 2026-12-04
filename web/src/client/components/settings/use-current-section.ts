import { useEffect, useState } from "react";

/** Where a jumped-to section's top lands: the 60 px top bar plus the 16 px scroll padding. */
const ANCHOR_LINE_PX = 60 + 16 + 8;

/**
 * The section in view, for the section nav's `aria-current`: the last one whose top has
 * reached the line under the top bar. At the very bottom of the page, where the last short
 * sections can't scroll up to that line, a section chosen from the nav wins, and otherwise the
 * last one. `rendered` is false while the sections aren't on the page (loading, signed out).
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
      const sections = sectionIds
        .map((id) => document.getElementById(id))
        .filter((el): el is HTMLElement => el !== null);
      const first = sections[0];
      const last = sections.at(-1);
      if (!first || !last) return;
      const root = document.documentElement;
      const atBottom = window.innerHeight + window.scrollY >= root.scrollHeight - 2;
      if (atBottom) {
        const chosen = window.location.hash.slice(1);
        const top = (el: HTMLElement) => el.getBoundingClientRect().top;
        const visible = sections.filter((el) => top(el) < window.innerHeight);
        setCurrent(visible.some((el) => el.id === chosen) ? chosen : last.id);
        return;
      }
      let next = first.id;
      for (const el of sections) {
        if (el.getBoundingClientRect().top <= ANCHOR_LINE_PX) next = el.id;
      }
      setCurrent(next);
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
