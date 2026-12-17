CREATE TABLE `backup_objects` (
	`path` text PRIMARY KEY NOT NULL,
	`size` integer NOT NULL,
	`mtime` integer NOT NULL,
	`uploaded_at` integer NOT NULL,
	`gone_since` integer
);
--> statement-breakpoint
CREATE INDEX `backup_objects_gone_idx` ON `backup_objects` (`gone_since`);--> statement-breakpoint
CREATE TABLE `backup_state` (
	`id` integer PRIMARY KEY NOT NULL,
	`last_at` integer,
	`last_database` text,
	`pending` integer DEFAULT 0 NOT NULL,
	`error` text,
	`updated_at` integer NOT NULL
);
