import { createFileRoute } from "@tanstack/react-router";
import { SessionHistoryView } from "@/components/session/session-history";
import { useSessionsState } from "./sessions";

export const Route = createFileRoute("/sessions/")({
  component: SessionHistory,
});

function SessionHistory() {
  const state = useSessionsState();
  return state ? <SessionHistoryView {...state} /> : null;
}
