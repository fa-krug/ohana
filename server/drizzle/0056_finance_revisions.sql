CREATE TABLE `fin_revisions` (
	`family_id` text PRIMARY KEY NOT NULL,
	`revision` integer NOT NULL,
	FOREIGN KEY (`family_id`) REFERENCES `families`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
-- Hand-written: every row written to or deleted from what the insights are made of raises the
-- family's revision, in the same transaction and whichever process writes (the server, the worker's
-- bank sync). Nothing for a family being deleted: its row goes with it.
CREATE TRIGGER `fin_transactions_insert_revision` AFTER INSERT ON `fin_transactions` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_transactions_update_revision` AFTER UPDATE ON `fin_transactions` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_transactions_delete_revision` AFTER DELETE ON `fin_transactions` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_accounts_insert_revision` AFTER INSERT ON `fin_accounts` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_accounts_update_revision` AFTER UPDATE ON `fin_accounts` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_accounts_delete_revision` AFTER DELETE ON `fin_accounts` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_categories_insert_revision` AFTER INSERT ON `fin_categories` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_categories_update_revision` AFTER UPDATE ON `fin_categories` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_categories_delete_revision` AFTER DELETE ON `fin_categories` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_settings_insert_revision` AFTER INSERT ON `fin_settings` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_settings_update_revision` AFTER UPDATE ON `fin_settings` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_settings_delete_revision` AFTER DELETE ON `fin_settings` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_bank_links_insert_revision` AFTER INSERT ON `fin_bank_links` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_bank_links_update_revision` AFTER UPDATE ON `fin_bank_links` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_bank_links_delete_revision` AFTER DELETE ON `fin_bank_links` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_insight_dismissals_insert_revision` AFTER INSERT ON `fin_insight_dismissals` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_insight_dismissals_update_revision` AFTER UPDATE ON `fin_insight_dismissals` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = new.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
--> statement-breakpoint
CREATE TRIGGER `fin_insight_dismissals_delete_revision` AFTER DELETE ON `fin_insight_dismissals` BEGIN
	INSERT INTO `fin_revisions` (`family_id`, `revision`)
		SELECT `id`, 1 FROM `families` WHERE `id` = old.`family_id`
		ON CONFLICT (`family_id`) DO UPDATE SET `revision` = `revision` + 1;
END;
