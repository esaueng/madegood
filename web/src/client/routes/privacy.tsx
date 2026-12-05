import { createFileRoute } from "@tanstack/react-router";
import { PrivacyPolicy } from "@/components/privacy-policy";
import { useSiteConfig } from "@/lib/site-config";

export const Route = createFileRoute("/privacy")({
  // The header band runs edge to edge; the page centers its own text.
  staticData: { layout: "bleed" },
  component: Privacy,
});

function Privacy() {
  // Undefined until the configuration loads (or if it fails): the policy then makes no claim
  // about whether this server shares sessions.
  const { data } = useSiteConfig();
  return <PrivacyPolicy sharing={data?.sharing} />;
}
