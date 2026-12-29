module Faqieh
  module Recovery
    FILE = "recovery.sqlite3"
    TABLES = %w[settings media playlists members authors pictures transcripts individual_pauses changes].freeze

    # SQLite's rollback journal commits the catalog and its attached recovery
    # database together. Timed passages are rebuilt from files, never mirrored.
    def protect_catalog
      backup = File.join(directory, FILE)
      raise ArgumentError if File.symlink?(backup)
      run("ATTACH DATABASE ? AS recovery", backup)
      @db.execute("PRAGMA recursive_triggers=ON")
      transaction do
        TABLES.each { |table| mirror(table) }
        raise ArgumentError unless first("SELECT value FROM recovery.copy_settings WHERE key='uuid'")&.fetch("value") == get("uuid")
      end
    end

    def self.restore(directory, uuid)
      path = File.join(directory, FILE)
      raise ArgumentError unless File.file?(path) && !File.symlink?(path)
      file = File.join(directory, "library.sqlite3")
      tmp = "#{file}.#{SecureRandom.hex(8)}"
      db = SQLite3::Database.new(tmp)
      begin
        db.execute("ATTACH DATABASE ? AS recovery", path)
        raise ArgumentError unless db.get_first_value("PRAGMA recovery.quick_check") == "ok"
        raise ArgumentError unless db.get_first_value("SELECT value FROM recovery.copy_settings WHERE key='uuid'") == uuid
        db.execute("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT)")
        db.execute_batch(Library::SCHEMA)
        db.transaction do
          TABLES.each { |table| db.execute("INSERT OR REPLACE INTO main.#{table} SELECT * FROM recovery.copy_#{table}") }
          db.execute("DELETE FROM settings WHERE key='titles'")
          db.execute("INSERT INTO rebuild SELECT media_id,language FROM transcripts")
          db.execute("INSERT OR REPLACE INTO settings VALUES ('rebuilding',(SELECT count(*) FROM rebuild))")
        end
        raise ArgumentError if db.get_first_value("PRAGMA main.foreign_key_check")
        raise ArgumentError unless db.get_first_value("PRAGMA main.quick_check") == "ok"
      ensure
        db.close
      end
      damaged = "#{file}.damaged-#{SecureRandom.hex(6)}"
      ["", "-journal", "-wal", "-shm"].each do |suffix|
        File.rename(file + suffix, damaged + suffix) if File.exist?(file + suffix)
      end
      File.rename(tmp, file)
    ensure
      FileUtils.rm_f(tmp) if tmp
    end

    def rebuild_progress
      total = get("rebuilding").to_i
      return if total.zero?
      remaining = first("SELECT count(*) AS n FROM rebuild")["n"]
      {total:, done: total - remaining}
    end

    def rebuild_batch
      # A failed legacy file migration is retried on writable reopen.
      # Its missing versioned path is not evidence of a lost transcript.
      return false if @migration_interrupted
      rows = run("SELECT * FROM rebuild LIMIT 4")
      return false if rows.empty?
      transaction do
        rows.each do |row|
          id, lang = row.values_at("media_id", "language")
          begin
            index_passages(id, lang, JSON.parse(File.binread(transcript(id, lang))))
          rescue JSON::ParserError, Errno::ENOENT, Errno::EACCES, Errno::EPERM, Errno::EISDIR, ArgumentError
            raise unless mounted?
            run("DELETE FROM passages WHERE media_id=? AND language=?", id, lang)
            run("UPDATE media SET transcript_failed=1 WHERE id=?", id)
            run("DELETE FROM transcripts WHERE media_id=? AND language=?", id, lang)
          end
          run("DELETE FROM rebuild WHERE media_id=? AND language=?", id, lang)
        end
      end
      true
    end

    private

    # Older libraries reused one JSON file per language. Prefer the committed
    # passages, since an interrupted correction could have replaced that file.
    # A restored legacy backup only has the original JSON to rebuild from.
    def upgrade_transcripts
      run("SELECT * FROM transcripts").each do |row|
        id, lang, revision = row.values_at("media_id", "language", "revision")
        path = transcript(id, lang, revision)
        next if File.exist?(path)
        old = transcript(id, lang, nil)
        next unless File.file?(old) && !File.symlink?(old)
        rows = run(<<~SQL, id, lang)
          SELECT start AS start_time,finish AS end_time,body AS content
          FROM passages WHERE media_id=? AND language=? ORDER BY id
        SQL
        if rows.empty?
          next unless first("SELECT 1 FROM rebuild WHERE media_id=? AND language=?", id, lang)
          rows = JSON.parse(File.binread(old))
        end
        write_transcript(path, rows)
        FileUtils.rm_f(old)
      rescue JSON::ParserError
        next
      end
      set("versioned_text", "1")
    rescue SystemCallError, IOError
      @migration_interrupted = true
    end

    def mirror(table)
      columns = run("PRAGMA main.table_info(#{table})")
      keys = columns.select { it["pk"].positive? }.map { it["name"] }
      names = columns.map { it["name"] }
      raise ArgumentError if keys.empty? || names.any? { !it.match?(/\A[a-z_]+\z/) }
      copy = "copy_#{table}"
      unless first("SELECT 1 FROM recovery.sqlite_schema WHERE name=?", copy)
        run("CREATE TABLE recovery.#{copy} AS SELECT * FROM main.#{table}")
        run("CREATE UNIQUE INDEX recovery.#{copy}_keys ON #{copy}(#{keys.join(',')})")
      end
      values = names.map { "NEW.#{it}" }.join(",")
      match = keys.map { "#{it}=OLD.#{it}" }.join(" AND ")
      # A conflict policy on the outer UPSERT also governs trigger statements.
      # Delete the old key first so either policy writes the new row.
      @db.execute_batch(<<~SQL)
        CREATE TEMP TRIGGER protect_#{table}_insert AFTER INSERT ON main.#{table} BEGIN
          INSERT INTO #{copy} VALUES(#{values});
        END;
        CREATE TEMP TRIGGER protect_#{table}_update AFTER UPDATE ON main.#{table} BEGIN
          DELETE FROM #{copy} WHERE #{match};
          INSERT INTO #{copy} VALUES(#{values});
        END;
        CREATE TEMP TRIGGER protect_#{table}_delete AFTER DELETE ON main.#{table} BEGIN
          DELETE FROM #{copy} WHERE #{match};
        END;
      SQL
    end
  end
end
