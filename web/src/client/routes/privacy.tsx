import { createFileRoute } from "@tanstack/react-router";
import { PrivacyPolicy } from "@/components/privacy-policy";

export const Route = createFileRoute("/privacy")({
  // The header band runs edge to edge; the page centers its own text.
  staticData: { layout: "bleed" },
  component: PrivacyPolicy,
});
