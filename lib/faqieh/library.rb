require_relative "database"
require_relative "collections"
require_relative "recovery"
require_relative "search"
require_relative "arabic_index"

module Faqieh
  class Library < Database
    include Collections
    include Recovery
    include ArabicIndex
    TYPES = { "audio/webm" => "webm", "audio/mpeg" => "mp3", "audio/mp4" => "m4a",
              "audio/ogg" => "ogg", "audio/wav" => "wav", "audio/x-wav" => "wav", "audio/flac" => "flac" }.freeze

    def initialize(directory, readonly: false)
      super(directory, "library.sqlite3", readonly:)
      @db.execute_batch(File.read(File.join(__dir__, "schema.sql"))) unless readonly
      set("uuid", SecureRandom.uuid) unless readonly || get("uuid")
      raise ArgumentError unless get("format") == "1" && get("uuid")
      @db.create_function("normalized", 1) { |fn, text| fn.result = Library.normalize(text.to_s) }
      if !readonly && !get("titles")
        transaction do
          run("INSERT INTO media_titles(rowid,terms) SELECT id,normalized(title) FROM media WHERE saved_at IS NOT NULL")
          set("titles", "1")
        end
      end
      prepare_arabic_index
      @file = File.join(directory, "library.sqlite3") if directory
      @identity = File.stat(@file) if @file
      protect_catalog if directory && !readonly
      @readonly = true unless directory
    rescue StandardError
      close if @db && @lock
      raise
    end

    def mounted?
      @file && File.stat(@file).then { it.dev == @identity.dev && it.ino == @identity.ino }
    rescue SystemCallError
      false
    end

    def self.media_path(id)
      number = Integer(id)
      raise ArgumentError if number <= 0
      width = [9, (number.to_s.size + 2) / 3 * 3].max
      File.join("media", *number.to_s.rjust(width, "0").scan(/.../))
    end

    def folder(id) = File.join(directory, self.class.media_path(id))
    def audio(row) = File.join(folder(row.fetch("id")), "audio.#{TYPES.fetch(row.fetch("type"))}")
    def partial(id) = File.join(folder(id), "audio.part")

    def transcript(id, language)
      raise ArgumentError unless %w[ar en].include?(language)
      File.join(folder(id), "transcript.#{language}.json")
    end

    def item(id) = first("SELECT * FROM media WHERE id=?", id)
    def saved(id) = first("SELECT * FROM media WHERE id=? AND saved_at IS NOT NULL", id)
    def transcripts_after = get("transcripts_after").to_f
    def any? = !first("SELECT 1 FROM media WHERE saved_at IS NOT NULL LIMIT 1").nil?

    def cards(ids)
      return {} if ids.empty?
      rows = run(<<~SQL, JSON.generate(ids))
        SELECT id, state, bytes, total, saved_at, transcript_failed,
               EXISTS(SELECT 1 FROM members WHERE media_id=media.id AND owned=1) AS playlist_owned
        FROM media WHERE id IN (SELECT value FROM json_each(?))
      SQL
      rows.to_h { |row| [row["id"], row] }
    end

    def begin_tracking(kind, record)
      if record["revision"]
        run("INSERT OR IGNORE INTO changes(kind,resource_id,revision,pending) VALUES (?,?,?,0)", kind, record.fetch("id"), record["revision"])
      end
      run("INSERT OR IGNORE INTO settings VALUES ('checkpoint',?)", record["checkpoint"]) if record["checkpoint"]
    end

    def update_metadata(record)
      id = record.fetch("id")
      metadata = record.except("audio", "position")
      transaction do
        associate(record)
        run("UPDATE media SET title=?,metadata=?,excluded=0 WHERE id=?", record.fetch("title"), JSON.generate(metadata), id)
      end
    end

    def enqueue(record, individual: true)
      id = record.fetch("id")
      source = record.fetch("audio")
      type = source.fetch("type").split(";").first
      raise ArgumentError unless TYPES.key?(type) && source.fetch("bytes").positive?
      begin_tracking("media", record)
      metadata = record.except("audio", "position")
      run(<<~SQL, id, record.fetch("title"), JSON.generate(metadata), type, source.fetch("bytes"), source["checksum"], individual ? 1 : 0, Time.now.to_f)
        INSERT INTO media(id,title,metadata,type,total,checksum,individual,queued_at)
        VALUES(?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET individual=max(individual,excluded.individual),
          attempts=CASE WHEN state='failed' THEN 0 ELSE attempts END,
          retry_at=CASE WHEN state='failed' THEN 0 ELSE retry_at END,
          state=CASE WHEN saved_at IS NULL AND state='failed' THEN 'queued' ELSE state END
      SQL
    end

    def complete(id, digest, record = nil)
      transaction do
        record ||= JSON.parse(item(id).fetch("metadata"))
        associate(record)
        run("UPDATE media SET metadata=?,title=? WHERE id=?", JSON.generate(record.except("audio", "position")), record.fetch("title"), id)
        run("UPDATE media SET state='saved', transcript_failed=2, digest=?, bytes=total, saved_at=? WHERE id=?", digest, Time.now.to_f, id)
      end
    end

    def self.normalize(text)
      text.unicode_normalize(:nfkd).gsub(/[\p{M}ـ]/, "").tr("ى", "ي").downcase
    end

    def index(id, language, segments, revision)
      path = transcript(id, language)
      File.write("#{path}.part", JSON.generate(segments))
      transaction do
        index_passages(id, language, segments)
        run("INSERT OR REPLACE INTO transcripts VALUES(?,?,?)", id, language, revision)
        run("DELETE FROM rebuild WHERE media_id=? AND language=?", id, language)
        File.rename("#{path}.part", path)
      end
    end

    def index_passages(id, language, segments)
      raise ArgumentError unless segments.is_a?(Array) && !segments.empty? && segments.all? do |s|
        s.is_a?(Hash) && s["content"].is_a?(String) && s["start_time"].is_a?(Numeric) && s["end_time"].is_a?(Numeric)
      end
      run("DELETE FROM passages WHERE media_id=? AND language=?", id, language)
      @db.prepare("INSERT INTO passages(media_id,language,start,finish,body,terms) VALUES (?,?,?,?,?,?)") do |stmt|
        segments.each do |s|
          stmt.execute!([id, language, s["start_time"], s["end_time"], s["content"], self.class.normalize(s["content"])])
        end
      end
    end

    def search(query, offset: 0) = Search.new(self, query, {}).results(offset)
  end
end
