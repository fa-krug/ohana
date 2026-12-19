-- The family's AI always reads the knowledge base (summaries, keywords, every page of PDFs and
-- images): the switch is gone, so every family's folder has it on.
UPDATE `kb_folders` SET `ai_scans` = 1;
