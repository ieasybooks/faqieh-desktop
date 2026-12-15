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
          run(<<~SQL, cursor, last, last)
            INSERT INTO arabic_search(rowid,terms)
            SELECT id,terms FROM passages WHERE id>? AND (? IS NULL OR id<=?) ORDER BY id
          SQL
          run("UPDATE arabic_index SET through=?", last)
        end
      end
      @backfill = !last.nil?
      true
    end

    private

    def load_tokenizer
      @db.enable_load_extension(true)
      begin
        @db.load_extension(EXTENSION)
      ensure
        @db.enable_load_extension(false)
      end
      true
    rescue SQLite3::SQLException, NotImplementedError => error
      warn "Arabic tokenizer unavailable (#{error.class}), using standard search"
      false
    end

    def index_state = first("SELECT * FROM arabic_index")

    def current_index?(state = index_state)
      state && state["version"] == REVISION && state["missed"].zero?
    end

    def prepare_arabic_index
      return unless load_tokenizer
      if read_only?
        @arabic = index_tables? && current_index?
        return
      end

      transaction do
        resume = index_tables? && current_index?
        @db.execute_batch(File.read(File.join(__dir__, "arabic_index.sql")))
        unless resume
          run("INSERT INTO arabic_search(arabic_search) VALUES('delete-all')")
          run("DELETE FROM arabic_index")
          run("INSERT INTO arabic_index(version,missed,through) VALUES(?,0,0)", REVISION)
        end
        @backfill = !index_state["through"].nil?
      end
      @arabic = true
      backfill_arabic_index
    rescue SQLite3::FullException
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
