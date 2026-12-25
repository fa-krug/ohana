ALTER TABLE `ai_settings` ADD `documents_consent_host` text;--> statement-breakpoint
ALTER TABLE `ai_settings` ADD `documents_consent_at` integer;--> statement-breakpoint
ALTER TABLE `ai_settings` ADD `documents_consent_by_id` text REFERENCES users(id) ON DELETE set null;