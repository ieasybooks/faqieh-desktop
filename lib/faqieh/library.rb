require "tempfile"
require_relative "database"
require_relative "device"
require_relative "download_space"
require_relative "collections"
require_relative "recovery"
require_relative "search"
require_relative "arabic_index"

module Faqieh
  class Library < Database
    include Collections
    include Recovery
    include ArabicIndex
    SCHEMA = File.read(File.join(__dir__, "schema.sql")).freeze
    TYPES = { "audio/webm" => "webm", "audio/mpeg" => "mp3", "audio/mp4" => "m4a",
              "audio/ogg" => "ogg", "audio/wav" => "wav", "audio/x-wav" => "wav", "audio/flac" => "flac" }.freeze

    def initialize(directory, readonly: false, lease: nil, defer_backfill: false)
      @lease = lease
      super(directory, "library.sqlite3", readonly:)
      @db.execute_batch(SCHEMA) unless readonly
      set("uuid", SecureRandom.uuid) unless readonly || get("uuid")
      raise ArgumentError unless get("format") == "1" && get("uuid")
      @db.create_function("normalized", 1) { |fn, text| fn.result = Library.normalize(text.to_s) }
      if !readonly && !get("titles")
        transaction do
          run("INSERT INTO media_titles(rowid,terms) SELECT id,normalized(title) FROM media WHERE saved_at IS NOT NULL")
          set("titles", "1")
        end
      end
      @file = File.join(directory, "library.sqlite3") if directory
      @identity = File.stat(@file) if @file
      prepare_arabic_index(defer_backfill:)
      if directory && !readonly
        protect_catalog
        upgrade_transcripts unless get("versioned_text")
        run("INSERT OR IGNORE INTO settings SELECT 'checkpoint','0' WHERE EXISTS(SELECT 1 FROM media) OR EXISTS(SELECT 1 FROM playlists)")
      end
      @readonly = true unless directory
    rescue StandardError
      close if @db && @lock
      @lease&.close
      raise
    end

    def close
      super
      @lease&.close
    end

    def mounted?
      @file && File.stat(@file).then { it.dev == @identity.dev && it.ino == @identity.ino }
    rescue SystemCallError
      false
    end

    # SQLite can report a quota as a generic I/O error even on a drive
    # with free space. Rolling back a large indexing transaction can
    # release more than the queue reserve. Check the full headroom needed
    # to resume, using a temporary file on the same volume.
    def full_after_io_error?
      return false unless mounted? && !read_only?
      probe_write { |file| DownloadSpace.write_blocks(file, DownloadSpace::HEADROOM) }
      false
    rescue *DownloadSpace::FULL
      true
    rescue SystemCallError, IOError
      # Windows can map a quota failure to a generic write error.
      # GetDiskFreeSpaceEx reports bytes available to this user.
      Gem.win_platform? && below_headroom?
    end

    private def below_headroom?
      Device.free_bytes(directory) < DownloadSpace::HEADROOM
    rescue Device::SpaceUnavailable, SystemCallError
      false
    end

    private def probe_write(&block)
      Tempfile.create("faqieh-space", @directory, anonymous: true, &block)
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

    def transcript_revision(id, language)
      first("SELECT revision FROM transcripts WHERE media_id=? AND language=?", id, language)&.fetch("revision")
    end

    # The catalog and its backup commit the name of the active revision.
    # A crash before commit leaves the previous file intact and readable.
    def transcript(id, language, revision = transcript_revision(id, language))
      raise ArgumentError unless %w[ar en].include?(language)
      suffix = ".#{Digest::SHA256.hexdigest(revision)}" if revision
      File.join(folder(id), "transcript.#{language}#{suffix}.json")
    end

    def transcript_files(id, language)
      raise ArgumentError unless %w[ar en].include?(language)
      names = Dir.glob("transcript.#{language}.*", base: folder(id))
      names.grep(/\Atranscript\.\w+\.(?:[0-9a-f]{64}\.)?json(?:\.part)?\z/).map { File.join(folder(id), it) }
    end

    def item(id) = first("SELECT * FROM media WHERE id=?", id)
    def saved(id) = first("SELECT * FROM media WHERE id=? AND saved_at IS NOT NULL", id)
    def transcripts_after = get("transcripts_after").to_f
    def any? = !first("SELECT 1 FROM media WHERE saved_at IS NOT NULL LIMIT 1").nil?

    def cards(ids)
      return {} if ids.empty?
      rows = run(<<~SQL, JSON.generate(ids))
        SELECT id, state, bytes, total, saved_at, transcript_failed, json_extract(metadata,'$.audio_version') AS audio_version,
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
      row = item(id)
      return false unless row
      unless row["saved_at"]
        # Only the transfer may change the recording identity of a partial.
        run("UPDATE media SET title=?,excluded=0 WHERE id=?", record.fetch("title"), id)
        return false
      end
      same_audio = matches_recording?(row, record)
      unless same_audio
        # Timings and retry requests must continue to describe the saved file.
        previous = JSON.parse(row["metadata"])
        metadata["duration"] = previous["duration"]
        metadata["audio_version"] = previous["audio_version"]
        metadata["transcripts"] = run("SELECT * FROM transcripts WHERE media_id=?", id).to_h { |t| [t["language"], t["revision"]] }
      end
      withdrawn = same_audio ? %w[ar en] - record.fetch("transcripts").keys : []
      transaction do
        associate(record)
        run("UPDATE media SET title=?,metadata=?,excluded=0 WHERE id=?", record.fetch("title"), JSON.generate(metadata), id)
        if same_audio
          withdrawn.each do |lang|
            run("DELETE FROM passages WHERE media_id=? AND language=?", id, lang)
            run("DELETE FROM transcripts WHERE media_id=? AND language=?", id, lang)
            run("DELETE FROM rebuild WHERE media_id=? AND language=?", id, lang)
          end
        else
          run("UPDATE media SET transcript_failed=0 WHERE id=?", id)
        end
      end
      withdrawn.each do |lang|
        transcript_files(id, lang).each { File.unlink(it) }
      rescue Errno::ENOENT
        next
      end
      same_audio
    end

    private def matches_recording?(row, record)
      source = record["audio"]
      return false unless source && row["type"] == Library.audio_type(source) && row["total"] == source["bytes"]
      return row["checksum"] == source["checksum"] if row["checksum"] || source["checksum"]

      record["audio_version"] && JSON.parse(row["metadata"])["audio_version"] == record["audio_version"]
    end

    def self.media_type(value) = value.to_s.partition(";").first.strip.downcase

    def self.supported_audio_type(value, bytes)
      type = media_type(value)
      type if bytes.is_a?(Integer) && bytes.positive? && TYPES.key?(type)
    end

    def self.audio_type(source)
      supported_audio_type(source.fetch("type"), source.fetch("bytes")) || raise(ArgumentError)
    end

    def enqueue(record, individual: true)
      id = record.fetch("id")
      source = record.fetch("audio")
      type = Library.audio_type(source)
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
        track_artwork("media", record)
        associate(record)
        run("UPDATE media SET metadata=?,title=? WHERE id=?", JSON.generate(record.except("audio", "position")), record.fetch("title"), id)
        run("UPDATE media SET state='saved', transcript_failed=2, digest=?, bytes=total, saved_at=? WHERE id=?", digest, Time.now.to_f, id)
      end
    end

    def self.normalize(text)
      text.unicode_normalize(:nfkd).gsub(/[\p{M}ـ]/, "").tr("ى", "ي").downcase
    end

    def index(id, language, segments, revision)
      path = transcript(id, language, revision)
      write_transcript(path, segments) do
        index_passages(id, language, segments)
        run("INSERT OR REPLACE INTO transcripts VALUES(?,?,?)", id, language, revision)
        run("DELETE FROM rebuild WHERE media_id=? AND language=?", id, language)
      end
      (transcript_files(id, language) - [path]).each { FileUtils.rm_f(it) }
    end

    private def write_transcript(path, segments)
      File.open("#{path}.part", "wb") do |file|
        file.write(JSON.generate(segments))
        file.fsync
      end
      transaction do
        yield if block_given?
        File.rename("#{path}.part", path)
        begin
          File.open(File.dirname(path), &:fsync) unless Gem.win_platform?
        rescue Errno::EINVAL, Errno::ENOTSUP
          # Some removable filesystems do not support directory fsync.
        end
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

    # Each open list retains only IDs already shown. Drop old lists with the library.
    def start_search
      @search_lists ||= {}
      @search_lists.shift while @search_lists.size >= 512 || @search_lists.values.sum(&:size) > 100_000
      token = SecureRandom.hex(12)
      @search_lists[token] = []
      token
    end

    def search_history(token) = @search_lists&.fetch(token, nil)
  end
end
