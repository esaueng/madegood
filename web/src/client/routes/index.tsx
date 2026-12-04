import { createFileRoute } from "@tanstack/react-router";
import type { DownloadState } from "@/components/download-button";
import { HomePage } from "@/components/home-page";
import { useSiteConfig } from "@/lib/site-config";

export const Route = createFileRoute("/")({
  // The hero band runs edge to edge; the page puts SITE_CONTAINER around its own sections.
  staticData: { layout: "bleed" },
  component: Home,
});

function Home() {
  const { data, isPending } = useSiteConfig();
  // Until the configuration loads the state is unknown; if it fails, the download is unset.
  const download: DownloadState = isPending ? undefined : (data?.download ?? null);
  return <HomePage download={download} />;
}
