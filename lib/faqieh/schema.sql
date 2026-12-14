INSERT OR IGNORE INTO settings VALUES('format','1');
CREATE TABLE IF NOT EXISTS media (
  id INTEGER PRIMARY KEY, title TEXT NOT NULL, metadata TEXT NOT NULL,
  type TEXT NOT NULL, total INTEGER NOT NULL, checksum TEXT, digest TEXT,
  state TEXT NOT NULL DEFAULT 'queued', bytes INTEGER NOT NULL DEFAULT 0,
  etag TEXT, queued_at REAL NOT NULL, saved_at REAL, individual INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0, retry_at REAL DEFAULT 0,
  transcript_failed INTEGER NOT NULL DEFAULT 0, excluded INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS queue ON media(state,individual DESC,queued_at);
CREATE INDEX IF NOT EXISTS newest ON media(saved_at DESC);
CREATE INDEX IF NOT EXISTS largest ON media(total DESC) WHERE saved_at IS NOT NULL;
CREATE TABLE IF NOT EXISTS transcripts(
  media_id INTEGER REFERENCES media ON DELETE CASCADE, language TEXT, revision TEXT,
  PRIMARY KEY(media_id,language)
);
CREATE TABLE IF NOT EXISTS passages(
  id INTEGER PRIMARY KEY, media_id INTEGER REFERENCES media ON DELETE CASCADE,
  language TEXT NOT NULL, start REAL NOT NULL, finish REAL NOT NULL, body TEXT NOT NULL, terms TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS timed ON passages(media_id,language,start);
CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(terms,content='passages',content_rowid='id');
CREATE TRIGGER IF NOT EXISTS insert_passage AFTER INSERT ON passages BEGIN
  INSERT INTO search(rowid,terms) VALUES(new.id,new.terms);
END;
CREATE TRIGGER IF NOT EXISTS delete_passage AFTER DELETE ON passages BEGIN
  INSERT INTO search(search,rowid,terms) VALUES('delete',old.id,old.terms);
END;
CREATE INDEX IF NOT EXISTS pending_text ON media(transcript_failed) WHERE transcript_failed=2;
