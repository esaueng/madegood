/** The sticky top bar's height (TOP_BAR_HEIGHT in lib/layout.ts). */
const TOP_BAR_PX = 60;

/** Where a jumped-to section's top lands: the top bar plus the 16 px scroll padding. */
const ANCHOR_LINE_PX = TOP_BAR_PX + 16 + 8;

/** A section's id and where its box is in the viewport now. */
export type SectionBox = { id: string; top: number; bottom: number };

/**
 * The section in view: the last one whose top has reached the line under the top bar. At the
 * very bottom of the page, where the last short sections can't scroll up to that line, the
 * section chosen from the nav (`hash`) wins while any of it is on screen below the bar, and
 * otherwise the last section.
 */
export function pickCurrentSection({
  sections,
  viewportHeight,
  atBottom,
  hash,
}: {
  sections: SectionBox[];
  viewportHeight: number;
  atBottom: boolean;
  hash: string;
}): string | undefined {
  const first = sections[0];
  const last = sections.at(-1);
  if (!first || !last) return undefined;
  if (atBottom) {
    const chosen = sections.find((s) => s.id === hash);
    const onScreen = chosen && chosen.top < viewportHeight && chosen.bottom > TOP_BAR_PX;
    return onScreen ? chosen.id : last.id;
  }
  let current = first.id;
  for (const s of sections) if (s.top <= ANCHOR_LINE_PX) current = s.id;
  return current;
}
