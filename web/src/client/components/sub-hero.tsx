import type { ReactNode } from "react";
import { cn } from "@/lib/utils";

/**
 * The marketing pages' sub-hero: the brand gradient, dark in both themes like the home hero,
 * with room below for cards that overlap its edge.
 */
export function SubHero({
  title,
  children,
  after,
  overlap = false,
}: {
  title: string;
  children: ReactNode;
  /** Below the lead, such as the privacy policy's "Last updated". */
  after?: ReactNode;
  /** Leave room for cards that overlap the band's bottom edge. */
  overlap?: boolean;
}) {
  return (
    <header
      className={cn(
        "bg-[linear-gradient(180deg,#0B5470,#04243A)] pt-12 text-[#F4F5F2] sm:pt-14 [&_:focus-visible]:outline-white",
        overlap ? "pb-[84px]" : "pb-12 sm:pb-14",
      )}
    >
      <div className="mx-auto w-full max-w-3xl px-4 sm:px-6">
        <h1 className="text-[34px] font-extrabold leading-tight tracking-[-0.03em] sm:text-[44px]">
          {title}
        </h1>
        <p className="mt-2.5 max-w-[40em] text-[17px] text-[#D5E7EF] sm:text-lg">{children}</p>
        {after}
      </div>
    </header>
  );
}
