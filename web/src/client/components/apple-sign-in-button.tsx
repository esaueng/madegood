import { cn } from "@/lib/utils";
import { signInUrl } from "../../shared/sign-in";

/**
 * The website's one Sign in with Apple button, following Apple's Human Interface Guidelines
 * for custom buttons: an approved title, black on light backgrounds and white on dark ones
 * (never a brand colour), at least 140 × 30 pt, and a title about 43 % of the button's height
 * (19 px on a 44 px button).
 *
 * Apple's guidelines allow the Apple logo only from the artwork in Apple Design Resources,
 * never a redrawn one. When that artwork is added to `public/`, put it at the leading edge
 * with the button's full height.
 */
export function AppleSignInButton({ next, className }: { next: string; className?: string }) {
  return (
    <a
      href={signInUrl(next)}
      className={cn(
        "inline-flex h-11 min-w-[140px] items-center justify-center rounded-md px-6 text-[19px] font-medium leading-none",
        "bg-black text-white hover:bg-black/85 dark:bg-white dark:text-black dark:hover:bg-white/85",
        className,
      )}
    >
      Sign in with Apple
    </a>
  );
}
