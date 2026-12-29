CREATE VIRTUAL TABLE IF NOT EXISTS arabic_search USING fts5(
  terms, content='passages', content_rowid='id', tokenize='sqlite_tokenizer_ar'
);
CREATE TABLE IF NOT EXISTS arabic_index(version TEXT NOT NULL, missed INTEGER NOT NULL, through INTEGER);

-- An older app can still write passages without loading this extension.
-- Count each change persistently. Only a connection maintaining the Arabic
-- index cancels that count, in the same transaction, via its TEMP triggers.
CREATE TRIGGER IF NOT EXISTS count_insert AFTER INSERT ON passages BEGIN
  UPDATE arabic_index SET missed=missed+1;
END;
CREATE TRIGGER IF NOT EXISTS count_delete AFTER DELETE ON passages BEGIN
  UPDATE arabic_index SET missed=missed+1;
END;

CREATE TEMP TRIGGER index_insert AFTER INSERT ON main.passages BEGIN
  INSERT INTO arabic_search(rowid,terms)
    SELECT new.id,new.terms FROM arabic_index WHERE through IS NULL OR new.id<=through;
  UPDATE arabic_index SET missed=missed-1;
END;
CREATE TEMP TRIGGER index_delete AFTER DELETE ON main.passages BEGIN
  INSERT INTO arabic_search(arabic_search,rowid,terms)
    SELECT 'delete',old.id,old.terms FROM arabic_index WHERE through IS NULL OR old.id<=through;
  UPDATE arabic_index SET missed=missed-1;
END;
