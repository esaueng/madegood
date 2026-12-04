import { cva, type VariantProps } from "class-variance-authority";
import type * as React from "react";
import { cn } from "@/lib/utils";

/**
 * shadcn/ui button in Night Water's style (12 px radius, semibold). Every size is at least
 * 44 px tall on phones (WCAG 2.5.5); `sm` and `icon` shrink to 36 px from the `sm` breakpoint
 * up, where a pointer is likely. Focus uses the site-wide :focus-visible outline in
 * styles.css, so no variant adds its own ring.
 */
const buttonVariants = cva(
  "inline-flex shrink-0 cursor-pointer items-center justify-center gap-2 whitespace-nowrap rounded-lg border border-transparent font-semibold transition-[background-color,color,filter] disabled:pointer-events-none disabled:opacity-50 [&_svg]:pointer-events-none [&_svg]:shrink-0",
  {
    variants: {
      variant: {
        /** The page's main action: accent fill. */
        default: "bg-primary text-primary-foreground hover:brightness-110",
        /** Every other action: a quiet surface with a border. */
        secondary: "border-border bg-secondary text-secondary-foreground hover:bg-accent",
        /** Same look as secondary; kept so older call sites read as before. */
        outline: "border-border bg-secondary text-secondary-foreground hover:bg-accent",
        /** Irreversible actions (delete account): danger text on a soft danger fill. */
        destructive: "bg-destructive-soft text-destructive hover:border-destructive",
        /** Toolbar and inline actions without a box until hovered. */
        ghost: "text-foreground hover:bg-accent hover:text-accent-foreground",
        link: "rounded-sm text-accent-foreground underline-offset-4 hover:underline",
      },
      size: {
        default: "min-h-11 px-[18px] text-[15px] has-[>svg]:px-4",
        sm: "min-h-11 gap-1.5 rounded-[10px] px-3 text-sm has-[>svg]:px-2.5 sm:min-h-9",
        lg: "min-h-12 px-6 text-base has-[>svg]:px-5",
        icon: "size-11 sm:size-9",
      },
    },
    // A link has no box, but keeps the 44 px target on phones.
    compoundVariants: [{ variant: "link", class: "min-h-11 px-0 has-[>svg]:px-0 sm:min-h-0" }],
    defaultVariants: { variant: "default", size: "default" },
  },
);

function Button({
  className,
  variant,
  size,
  type = "button",
  ...props
}: React.ComponentProps<"button"> & VariantProps<typeof buttonVariants>) {
  return (
    <button
      data-slot="button"
      type={type}
      className={cn(buttonVariants({ variant, size, className }))}
      {...props}
    />
  );
}

export { Button, buttonVariants };
