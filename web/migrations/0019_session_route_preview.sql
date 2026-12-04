-- Route previews for session list thumbnails (src/server/lib/route-preview.ts). Expand
-- only: nullable columns the running Worker ignores. Post-processing fills preview_json;
-- reading a session list queues sessions processed before this, at most once per cooldown
-- (preview_requested_at). postprocess_claimed_at lets one delivery of a track work at a time.
ALTER TABLE `sessions` ADD `preview_json` text;--> statement-breakpoint
ALTER TABLE `sessions` ADD `preview_requested_at` integer;--> statement-breakpoint
ALTER TABLE `sessions` ADD `postprocess_claimed_at` integer;