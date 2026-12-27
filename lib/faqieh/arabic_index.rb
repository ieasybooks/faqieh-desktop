require "digest"

module Faqieh
  module ArabicIndex
    # The exact tokenizer revision also identifies its on-disk index format.
    REVISION = "5061544cc29b1cc6aaade15239ca56b123bf433a" # 0.1.16
    SUFFIX = case RUBY_PLATFORM
    when /mingw|mswin/ then "dll"
    when /darwin/ then "dylib"
    else "so"
    end
    EXTENSION = File.expand_path("../../native/sqlite_tokenizer_ar.#{SUFFIX}", __dir__)
    INDEX_SCHEMA = File.read(File.join(__dir__, "arabic_index.sql")).freeze
    # An APT upgrade can replace the extension before this process reopens
    # a library. Keep using standard search until a restart in that case.
    if RUBY_PLATFORM.include?("linux") && ENV["WERB_ROOT"]
      EXTENSION_DIGEST = begin
        Digest::SHA256.file(EXTENSION).hexdigest
      rescue SystemCallError
        nil
      end
    end
    BATCH = 512

    def arabic_index?
      return false unless @arabic && !@backfill
      state = index_state
      current_index?(state) && state["through"].nil?
    end

    # Keep searches on the original index until the final batch commits.
    # The cursor and the indexed rows always move together, even on removal
    # and reuse of the highest passage id between batches.
    def backfill_arabic_index
      return false unless @backfill
      last = nil
      transaction do
        state = index_state
        return false unless current_index?(state)
        cursor = state["through"]
        if cursor
          last = first("SELECT id FROM passages WHERE id>? ORDER BY id LIMIT 1 OFFSET ?", cursor, BATCH - 1)&.fetch("id")
          run(<<~SQL, cursor, BATCH)
            INSERT INTO arabic_search(rowid,terms)
            SELECT id,terms FROM passages WHERE id>? ORDER BY id LIMIT ?
          SQL
          run("UPDATE arabic_index SET through=?", last)
        end
      end
      @backfill = !last.nil?
      true
    end

    private

    def load_tokenizer
      if defined?(EXTENSION_DIGEST)
        return false unless EXTENSION_DIGEST && Digest::SHA256.file(EXTENSION).hexdigest == EXTENSION_DIGEST
      end
      @db.enable_load_extension(true)
      begin
        @db.load_extension(EXTENSION)
      ensure
        @db.enable_load_extension(false)
      end
      true
    rescue SQLite3::SQLException, NotImplementedError, SystemCallError => error
      warn "Arabic tokenizer unavailable (#{error.class}), using standard search"
      false
    end

    def index_state = first("SELECT * FROM arabic_index")

    def current_index?(state = index_state)
      state && state["version"] == REVISION && state["missed"].zero?
    end

    def prepare_arabic_index(defer_backfill:)
      return unless load_tokenizer
      if read_only?
        @arabic = index_tables? && current_index?
        return
      end

      transaction do
        resume = index_tables? && current_index?
        @db.execute_batch(INDEX_SCHEMA)
        unless resume
          run("INSERT INTO arabic_search(arabic_search) VALUES('delete-all')")
          run("DELETE FROM arabic_index")
          run("INSERT INTO arabic_index(version,missed,through) VALUES(?,0,0)", REVISION)
        end
        @backfill = !index_state["through"].nil?
      end
      @arabic = true
      backfill_arabic_index unless defer_backfill
    rescue SQLite3::FullException, SQLite3::IOException => error
      raise if error.is_a?(SQLite3::IOException) && !full_after_io_error?
      # The standard index stays usable. If setup committed, the download
      # worker can retry this batch under the usual disk-space pause.
      @backfill = false unless @arabic
      warn "Not enough space to prepare Arabic search"
    end

    def index_tables?
      first("SELECT count(*) AS n FROM sqlite_schema WHERE type='table' AND name IN ('arabic_index','arabic_search')")["n"] == 2
    end
  end
end
