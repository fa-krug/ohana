-- Hand-written: a file's people show with it on the devices (Finder's tags), so whatever changes
-- them changes the file for the devices (`GET …/knowledge/files/changes`): each row of
-- `kb_document_people` written or deleted gives its document's file the family's next number,
-- as lib/knowledge/files/changes.ts `bumpNodes` does. A document without a file (a linked folder's),
-- one deleted along with its file, or a family without a files state: nothing.
CREATE TRIGGER `kb_document_people_insert_file` AFTER INSERT ON `kb_document_people` BEGIN
	UPDATE `kb_files_state` SET `change` = `change` + 1
		WHERE `family_id` = (SELECT n.`family_id` FROM `kb_documents` d JOIN `kb_nodes` n ON n.`id` = d.`node_id` WHERE d.`id` = new.`document_id`);
	UPDATE `kb_nodes` SET
		`change` = (SELECT s.`change` FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`),
		`updated_at` = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)
		WHERE `id` = (SELECT `node_id` FROM `kb_documents` WHERE `id` = new.`document_id`)
			AND EXISTS (SELECT 1 FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`);
END;
--> statement-breakpoint
CREATE TRIGGER `kb_document_people_update_file` AFTER UPDATE ON `kb_document_people` BEGIN
	UPDATE `kb_files_state` SET `change` = `change` + 1
		WHERE `family_id` = (SELECT n.`family_id` FROM `kb_documents` d JOIN `kb_nodes` n ON n.`id` = d.`node_id` WHERE d.`id` = new.`document_id`);
	UPDATE `kb_nodes` SET
		`change` = (SELECT s.`change` FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`),
		`updated_at` = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)
		WHERE `id` = (SELECT `node_id` FROM `kb_documents` WHERE `id` = new.`document_id`)
			AND EXISTS (SELECT 1 FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`);
END;
--> statement-breakpoint
CREATE TRIGGER `kb_document_people_delete_file` AFTER DELETE ON `kb_document_people` BEGIN
	UPDATE `kb_files_state` SET `change` = `change` + 1
		WHERE `family_id` = (SELECT n.`family_id` FROM `kb_documents` d JOIN `kb_nodes` n ON n.`id` = d.`node_id` WHERE d.`id` = old.`document_id`);
	UPDATE `kb_nodes` SET
		`change` = (SELECT s.`change` FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`),
		`updated_at` = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)
		WHERE `id` = (SELECT `node_id` FROM `kb_documents` WHERE `id` = old.`document_id`)
			AND EXISTS (SELECT 1 FROM `kb_files_state` s WHERE s.`family_id` = `kb_nodes`.`family_id`);
END;
--> statement-breakpoint
-- Hand-written: a person renamed is a new name on their files (a no-op write of each of their rows,
-- which the trigger above turns into a number of its own per file).
CREATE TRIGGER `family_people_name_files` AFTER UPDATE OF `name` ON `family_people`
WHEN old.`name` IS NOT new.`name` BEGIN
	UPDATE `kb_document_people` SET `position` = `position` WHERE `person_id` = new.`id`;
END;
--> statement-breakpoint
-- Hand-written: the same for an account (its name, else its email's local part, is what families see).
CREATE TRIGGER `users_name_files` AFTER UPDATE OF `name`, `email` ON `users`
WHEN old.`name` IS NOT new.`name` OR old.`email` IS NOT new.`email` BEGIN
	UPDATE `kb_document_people` SET `position` = `position` WHERE `user_id` = new.`id`;
END;
--> statement-breakpoint
-- Hand-written: 0050's trigger again, now only when the card's person changes: it deleted and wrote
-- the row anew at every write of the columns, which told the devices of the file twice for nothing.
DROP TRIGGER `kb_documents_card_person`;
--> statement-breakpoint
CREATE TRIGGER `kb_documents_card_person` AFTER UPDATE OF `person_user_id`, `person_person_id` ON `kb_documents`
WHEN new.`people_edited` = 0
	AND (old.`person_user_id` IS NOT new.`person_user_id` OR old.`person_person_id` IS NOT new.`person_person_id`) BEGIN
	DELETE FROM `kb_document_people` WHERE `document_id` = new.`id`;
	INSERT INTO `kb_document_people` (`document_id`, `user_id`, `person_id`, `position`)
		SELECT new.`id`, new.`person_user_id`, CASE WHEN new.`person_user_id` IS NULL THEN new.`person_person_id` END, 0
		WHERE new.`person_user_id` IS NOT NULL OR new.`person_person_id` IS NOT NULL;
END;
