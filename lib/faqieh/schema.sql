CREATE TABLE IF NOT EXISTS changes(
  kind TEXT, resource_id INTEGER, revision TEXT NOT NULL, pending INTEGER DEFAULT 1,
  retry_at INTEGER DEFAULT 0, PRIMARY KEY(kind,resource_id)
);
CREATE INDEX IF NOT EXISTS prioritized_changes ON changes((revision='excluded') DESC, retry_at) WHERE pending=1;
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
CREATE TABLE IF NOT EXISTS rebuild(
  media_id INTEGER REFERENCES media ON DELETE CASCADE, language TEXT, PRIMARY KEY(media_id,language)
);
CREATE TABLE IF NOT EXISTS passages(
  id INTEGER PRIMARY KEY, media_id INTEGER REFERENCES media ON DELETE CASCADE,
  language TEXT NOT NULL, start REAL NOT NULL, finish REAL NOT NULL, body TEXT NOT NULL, terms TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS timed ON passages(media_id,language,start);
CREATE VIRTUAL TABLE IF NOT EXISTS media_titles USING fts5(terms);
CREATE TRIGGER IF NOT EXISTS remove_title AFTER DELETE ON media BEGIN
  DELETE FROM media_titles WHERE rowid=old.id;
END;
CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(terms,content='passages',content_rowid='id');
CREATE TRIGGER IF NOT EXISTS insert_passage AFTER INSERT ON passages BEGIN
  INSERT INTO search(rowid,terms) VALUES(new.id,new.terms);
END;
CREATE TRIGGER IF NOT EXISTS delete_passage AFTER DELETE ON passages BEGIN
  INSERT INTO search(search,rowid,terms) VALUES('delete',old.id,old.terms);
END;
CREATE INDEX IF NOT EXISTS pending_text ON media(transcript_failed) WHERE transcript_failed=2;
CREATE TABLE IF NOT EXISTS playlists (
  id INTEGER PRIMARY KEY, title TEXT NOT NULL, image TEXT, total INTEGER NOT NULL,
  excluded INTEGER NOT NULL DEFAULT 0, queued_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS members (
  playlist_id INTEGER REFERENCES playlists ON DELETE CASCADE, media_id INTEGER NOT NULL,
  position INTEGER NOT NULL, eligible INTEGER NOT NULL, owned INTEGER NOT NULL DEFAULT 0,
  added INTEGER NOT NULL DEFAULT 0, paused INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(playlist_id, media_id)
);
CREATE INDEX IF NOT EXISTS additions ON members(playlist_id) WHERE added=1;
CREATE INDEX IF NOT EXISTS membership ON members(media_id,owned);
CREATE INDEX IF NOT EXISTS playlist_order ON members(playlist_id,position);
CREATE TABLE IF NOT EXISTS authors (
  media_id INTEGER REFERENCES media ON DELETE CASCADE, kind TEXT, author_id INTEGER, name TEXT,
  PRIMARY KEY(media_id,kind,author_id)
);
CREATE INDEX IF NOT EXISTS by_author ON authors(kind,author_id,media_id);
CREATE TABLE IF NOT EXISTS pictures (
  owner TEXT NOT NULL, owner_id INTEGER NOT NULL, source TEXT NOT NULL,
  digest TEXT NOT NULL, mime TEXT NOT NULL, bytes INTEGER NOT NULL,
  PRIMARY KEY(owner,owner_id,source)
);
CREATE INDEX IF NOT EXISTS shared_pictures ON pictures(source);
CREATE INDEX IF NOT EXISTS picture_ref ON pictures(digest);
CREATE INDEX IF NOT EXISTS unsaved ON media(individual,queued_at) WHERE saved_at IS NULL;
CREATE TABLE IF NOT EXISTS individual_pauses (media_id INTEGER PRIMARY KEY REFERENCES media ON DELETE CASCADE);
