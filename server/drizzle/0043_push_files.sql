CREATE TABLE `push_file_devices` (
	`token_id` text PRIMARY KEY NOT NULL,
	`user_id` text NOT NULL,
	`relay_token` text NOT NULL,
	`created_at` integer NOT NULL,
	`updated_at` integer NOT NULL,
	`last_sent_at` integer,
	`last_error` text,
	FOREIGN KEY (`token_id`) REFERENCES `auth_tokens`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`user_id`) REFERENCES `users`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `push_file_devices_user_idx` ON `push_file_devices` (`user_id`);--> statement-breakpoint
CREATE TABLE `push_file_domains` (
	`token_id` text NOT NULL,
	`family_id` text NOT NULL,
	`domain_id` text NOT NULL,
	`pushed` text DEFAULT '' NOT NULL,
	PRIMARY KEY(`token_id`, `family_id`),
	FOREIGN KEY (`token_id`) REFERENCES `push_file_devices`(`token_id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `push_file_domains_family_idx` ON `push_file_domains` (`family_id`);