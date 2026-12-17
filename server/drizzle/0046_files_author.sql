ALTER TABLE `kb_nodes` ADD `written_by_id` text REFERENCES users(id) ON DELETE set null;--> statement-breakpoint
ALTER TABLE `kb_nodes` ADD `written_at` integer;--> statement-breakpoint
ALTER TABLE `kb_versions` ADD `written_by_id` text REFERENCES users(id) ON DELETE set null;--> statement-breakpoint
ALTER TABLE `kb_versions` ADD `written_at` integer;