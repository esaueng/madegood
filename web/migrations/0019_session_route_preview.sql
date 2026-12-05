-- Route previews for session list thumbnails (src/server/lib/route-preview.ts). Expand
-- only: nullable columns the running Worker ignores. Post-processing fills preview_json;
-- reading a session list queues sessions processed before this, at most once per cooldown
-- (preview_requested_at, with the marking request's random token). postprocess_claimed_at
-- and postprocess_claim_token let one delivery of a track work at a time.
ALTER TABLE `sessions` ADD `preview_json` text;--> statement-breakpoint
ALTER TABLE `sessions` ADD `preview_requested_at` integer;--> statement-breakpoint
ALTER TABLE `sessions` ADD `preview_request_token` text;--> statement-breakpoint
ALTER TABLE `sessions` ADD `postprocess_claimed_at` integer;--> statement-breakpoint
ALTER TABLE `sessions` ADD `postprocess_claim_token` text;