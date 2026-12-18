CREATE TABLE `deleted_families` (
	`family_id` text PRIMARY KEY NOT NULL,
	`deleted_at` integer NOT NULL
);
--> statement-breakpoint
ALTER TABLE `backup_state` ADD `database_at` integer;--> statement-breakpoint
ALTER TABLE `backup_state` ADD `files_state` text;