import { Download } from "lucide-react";
import { buttonVariants } from "@/components/ui/button";
import type { DownloadLink } from "@/lib/download-link";
import { cn } from "@/lib/utils";

/**
 * The landing page's download state (GET /api/config `download`, from `DOWNLOAD_URL`, see
 * docs/releasing.md): a link once it is set, `null` while it is unset, and `undefined` while
 * the configuration loads.
 */
export type DownloadState = DownloadLink | null | undefined;

const NEEDS = "Needs iOS 26, and watchOS 26 for the watch app.";

/**
 * The download button, only once `DOWNLOAD_URL` is set. Unset or still loading, there is no
 * button-shaped placeholder: `downloadNote` says what is going on in plain text instead.
 */
export function DownloadButton({
  download,
  className,
}: {
  download: DownloadState;
  className?: string;
}) {
  if (!download) return null;
  return (
    <a href={download.url} className={cn(buttonVariants({ size: "lg" }), className)}>
      <Download aria-hidden />
      {download.store === "testflight" ? "Join the TestFlight beta" : "Download on the App Store"}
    </a>
  );
}

/**
 * The line beside the download button: short under the hero, with the build-it-yourself hint
 * on the download card.
 */
export function downloadNote(download: DownloadState, place: "hero" | "card"): string {
  if (download === undefined) return "Checking…";
  if (download === null) {
    return place === "hero"
      ? `Coming soon to the App Store. ${NEEDS}`
      : `Coming soon to the App Store. ${NEEDS} Until then, you can build it from the source.`;
  }
  if (download.store === "testflight") return `Free beta on TestFlight. ${NEEDS}`;
  return place === "hero" ? `Free. ${NEEDS}` : `Free on the App Store. ${NEEDS}`;
}
