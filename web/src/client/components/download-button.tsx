import { Download } from "lucide-react";
import { buttonVariants } from "@/components/ui/button";
import type { DownloadLink } from "@/lib/download-link";

/**
 * The landing page's download call to action: a link once `DOWNLOAD_URL` is set
 * (docs/releasing.md), otherwise a plain notice.
 */
export function DownloadButton({ download }: { download: DownloadLink | null | undefined }) {
  if (download) {
    return (
      <a href={download.url} className={buttonVariants({ size: "lg" })}>
        <Download aria-hidden />
        {download.store === "testflight" ? "Join the TestFlight beta" : "Download on the App Store"}
      </a>
    );
  }
  // Plain text, not shaped like a button, so nothing suggests a download exists yet. It keeps
  // full contrast and the height of the buttons beside it.
  return (
    <p className="inline-flex h-10 items-center text-sm font-medium text-foreground">
      {download === undefined ? "Checking download availability…" : "Coming soon to the App Store"}
    </p>
  );
}
