CREATE TABLE `kb_files_state` (
	`family_id` text PRIMARY KEY NOT NULL,
	`epoch` text NOT NULL,
	`change` integer DEFAULT 0 NOT NULL,
	`pruned_change` integer DEFAULT 0 NOT NULL,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE TABLE `kb_node_tombstones` (
	`node_id` text PRIMARY KEY NOT NULL,
	`family_id` text NOT NULL,
	`change` integer NOT NULL,
	`deleted_at` integer NOT NULL,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `kb_node_tombstones_change_idx` ON `kb_node_tombstones` (`family_id`,`change`);--> statement-breakpoint
CREATE INDEX `kb_node_tombstones_deleted_idx` ON `kb_node_tombstones` (`deleted_at`);--> statement-breakpoint
CREATE TABLE `kb_nodes` (
	`id` text PRIMARY KEY NOT NULL,
	`family_id` text NOT NULL,
	`parent_id` text,
	`kind` text NOT NULL,
	`name` text NOT NULL,
	`name_key` text NOT NULL,
	`hash` text,
	`size` integer DEFAULT 0 NOT NULL,
	`mtime` integer DEFAULT 0 NOT NULL,
	`tags` text DEFAULT '[]' NOT NULL,
	`trashed_at` integer,
	`trashed_with` text,
	`imported_at` integer,
	`reviewed_at` integer,
	`change` integer NOT NULL,
	`created_by_id` text,
	`created_at` integer NOT NULL,
	`updated_at` integer NOT NULL,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`parent_id`) REFERENCES `kb_nodes`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`created_by_id`) REFERENCES `users`(`id`) ON UPDATE no action ON DELETE set null
);
--> statement-breakpoint
CREATE UNIQUE INDEX `kb_nodes_name_uniq` ON `kb_nodes` (`parent_id`,`name_key`) WHERE "kb_nodes"."trashed_with" is null;--> statement-breakpoint
CREATE UNIQUE INDEX `kb_nodes_root_uniq` ON `kb_nodes` (`family_id`) WHERE "kb_nodes"."parent_id" is null;--> statement-breakpoint
CREATE INDEX `kb_nodes_parent_idx` ON `kb_nodes` (`parent_id`,`name_key`);--> statement-breakpoint
CREATE INDEX `kb_nodes_change_idx` ON `kb_nodes` (`family_id`,`change`);--> statement-breakpoint
CREATE INDEX `kb_nodes_hash_idx` ON `kb_nodes` (`family_id`,`hash`);--> statement-breakpoint
CREATE INDEX `kb_nodes_trashed_idx` ON `kb_nodes` (`trashed_at`);--> statement-breakpoint
CREATE TABLE `kb_versions` (
	`node_id` text NOT NULL,
	`family_id` text NOT NULL,
	`hash` text NOT NULL,
	`size` integer NOT NULL,
	`mtime` integer NOT NULL,
	`replaced_at` integer NOT NULL,
	PRIMARY KEY(`node_id`, `hash`),
	FOREIGN KEY (`node_id`) REFERENCES `kb_nodes`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `kb_versions_hash_idx` ON `kb_versions` (`family_id`,`hash`);--> statement-breakpoint
CREATE INDEX `kb_versions_replaced_idx` ON `kb_versions` (`replaced_at`);--> statement-breakpoint
DROP INDEX `kb_documents_path_uniq`;--> statement-breakpoint
ALTER TABLE `kb_documents` ADD `node_id` text REFERENCES kb_nodes(id) ON DELETE cascade;--> statement-breakpoint
ALTER TABLE `kb_documents` ADD `trashed` integer DEFAULT false NOT NULL;--> statement-breakpoint
CREATE UNIQUE INDEX `kb_documents_node_uniq` ON `kb_documents` (`node_id`);--> statement-breakpoint
CREATE UNIQUE INDEX `kb_documents_path_uniq` ON `kb_documents` (`folder_id`,`path`) WHERE "kb_documents"."node_id" is null;