CREATE TABLE `kb_document_people` (
	`document_id` text NOT NULL,
	`user_id` text,
	`person_id` text,
	`position` integer DEFAULT 0 NOT NULL,
	FOREIGN KEY (`document_id`) REFERENCES `kb_documents`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`user_id`) REFERENCES `users`(`id`) ON UPDATE no action ON DELETE cascade,
	FOREIGN KEY (`person_id`) REFERENCES `family_people`(`id`) ON UPDATE no action ON DELETE cascade,
	CONSTRAINT "kb_document_people_one_of" CHECK(("kb_document_people"."user_id" is null) <> ("kb_document_people"."person_id" is null))
);
--> statement-breakpoint
CREATE UNIQUE INDEX `kb_document_people_user_uniq` ON `kb_document_people` (`document_id`,`user_id`);--> statement-breakpoint
CREATE UNIQUE INDEX `kb_document_people_person_uniq` ON `kb_document_people` (`document_id`,`person_id`);--> statement-breakpoint
CREATE INDEX `kb_document_people_user_idx` ON `kb_document_people` (`user_id`);--> statement-breakpoint
CREATE INDEX `kb_document_people_person_idx` ON `kb_document_people` (`person_id`);--> statement-breakpoint
ALTER TABLE `kb_documents` ADD `people_edited` integer DEFAULT false NOT NULL;--> statement-breakpoint
-- Hand-written: each document's card person becomes its first (and only) person.
INSERT INTO `kb_document_people` (`document_id`, `user_id`, `person_id`, `position`)
	SELECT `id`, `person_user_id`, CASE WHEN `person_user_id` IS NULL THEN `person_person_id` END, 0
	FROM `kb_documents` WHERE `person_user_id` IS NOT NULL OR `person_person_id` IS NOT NULL;--> statement-breakpoint
-- Hand-written: while no editor has set a document's people, they follow its card's person
-- whenever the card's columns are written (a new card, a card reset, invite acceptance, member removal).
CREATE TRIGGER `kb_documents_card_person` AFTER UPDATE OF `person_user_id`, `person_person_id` ON `kb_documents`
WHEN new.`people_edited` = 0 BEGIN
	DELETE FROM `kb_document_people` WHERE `document_id` = new.`id`;
	INSERT INTO `kb_document_people` (`document_id`, `user_id`, `person_id`, `position`)
		SELECT new.`id`, new.`person_user_id`, CASE WHEN new.`person_user_id` IS NULL THEN new.`person_person_id` END, 0
		WHERE new.`person_user_id` IS NOT NULL OR new.`person_person_id` IS NOT NULL;
END;
