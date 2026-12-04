-- Route previews for session list thumbnails (src/server/lib/route-preview.ts). Expand
-- only: nullable columns the running Worker ignores. Post-processing fills them; reading a
-- session list queues sessions processed before this (preview_version behind).
ALTER TABLE `sessions` ADD `preview_json` text;--> statement-breakpoint
ALTER TABLE `sessions` ADD `public_preview_json` text;--> statement-breakpoint
ALTER TABLE `sessions` ADD `preview_version` integer;