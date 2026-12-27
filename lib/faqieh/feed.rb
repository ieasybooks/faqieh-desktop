module Faqieh
  class Feed
    ROOT = "/api/v1/catalog/changes"
    DAY = 86_400
    TRACKED = <<~SQL.freeze
      (kind='media' AND EXISTS (SELECT 1 FROM media WHERE id=resource_id))
      OR (kind='playlist' AND EXISTS (SELECT 1 FROM playlists WHERE id=resource_id))
    SQL
    ERRORS = [*Catalog::TRANSPORT, Catalog::Failure, JSON::ParserError, KeyError, ArgumentError].freeze

    Deferred = Class.new(StandardError)
    attr_reader :status
    attr_accessor :reading

    def initialize(library, catalog, active:, &apply)
      @library, @catalog, @active, @apply = library, catalog, active, apply
      @retry_at = 0
      @limited_until = @library.get("catalog_after").to_f
      @refresh_after = @library.get("refresh_after").to_f
      @status = @library.catalog_pending? ? "pending" : "idle"
    end

    def request
      @status = "checking"
      @requested = true
      @retry_at = 0
    end

    def tick(now = Time.now.to_f)
      return unless @active.call && now >= @retry_at && now >= @limited_until
      checkpoint = @library.get("checkpoint")
      return unless checkpoint || @requested
      if @requested
        @library.run("UPDATE changes SET retry_at=0 WHERE pending=1")
      end
      if @requested || now >= @library.get("checked_at").to_i + DAY
        @status = "checking"
        receive(checkpoint.to_i)
        @requested = false
        @library.set("checked_at", now)
      end
      drain(now)
      @status = @library.catalog_pending? ? "pending" : "idle"
    rescue Catalog::Throttled => error
      @limited_until = error.retry_at
      @library.set("catalog_after", @limited_until)
      @status = "error"
    rescue *DownloadSpace::FULL
      raise
    rescue *ERRORS => e
      warn "Catalog check: #{e.class}"
      @status = "error"
      @retry_at = now + 300
    end

    private

    def receive(checkpoint)
      return unless @library.first("SELECT 1 FROM media LIMIT 1") || @library.first("SELECT 1 FROM playlists LIMIT 1")
      # No partially received exclusion may be applied after a failed check or restart.
      @library.run("CREATE TEMP TABLE IF NOT EXISTS incoming(kind,resource_id,revision NOT NULL,PRIMARY KEY(kind,resource_id))")
      @library.run("DELETE FROM incoming")
      path = "#{ROOT}?since=#{checkpoint}"
      seen = Set.new
      latest = mode = cursor = nil
      loop do
        page = @catalog.json(cursor ? "#{path}&cursor=#{URI.encode_www_form_component(cursor)}" : path).fetch("data")
        raise Catalog::Failure unless page.is_a?(Hash)
        latest ||= page.fetch("checkpoint")
        mode ||= page.fetch("mode")
        raise Catalog::Failure unless %w[snapshot incremental].include?(mode) && mode == page.fetch("mode")
        raise Catalog::Failure unless latest.is_a?(Integer) && latest >= 0 && latest == page.fetch("checkpoint")
        raise Catalog::Failure if mode == "incremental" && latest < checkpoint
        cursor = page.fetch("next_cursor")
        raise Catalog::Failure unless cursor.nil? || (cursor.is_a?(String) && !cursor.strip.empty? && seen.add?(cursor))
        stage(page.fetch("changes"))
        break unless cursor
      end
      @library.transaction do
        # Optional artwork is retried once per successful daily or manual
        # check. Its variant can become ready without a revision change.
        @library.run("UPDATE changes SET pending=1,retry_at=0 WHERE pending=2")
        @library.run(<<~SQL)
          INSERT INTO changes(kind,resource_id,revision)
          SELECT kind,resource_id,revision FROM incoming WHERE #{TRACKED}
          ON CONFLICT(kind,resource_id) DO UPDATE SET revision=excluded.revision,pending=1,retry_at=0
          WHERE changes.revision<>excluded.revision
        SQL
        @library.set("checkpoint", latest)
      end
    end

    def stage(changes)
      raise Catalog::Failure unless changes.is_a?(Array) && changes.all? do |row|
        row.is_a?(Hash) && %w[media playlist].include?(row["type"]) &&
          row["id"].is_a?(Integer) && row["revision"].is_a?(String) && !row["revision"].empty?
      end
      changes.each_slice(1000) do |rows|
        @library.run(<<~SQL, JSON.generate(rows))
          INSERT OR REPLACE INTO incoming
          SELECT value->>'type' AS kind,value->>'id' AS resource_id,value->>'revision' FROM json_each(?)
          WHERE #{TRACKED}
        SQL
      end
    end

    def drain(now)
      @library.run(<<~SQL, now, reading.to_i).each do |change|
        SELECT * FROM changes WHERE pending=1 AND retry_at<=?
          AND NOT(kind='media' AND resource_id=?) ORDER BY (revision='excluded') DESC, retry_at LIMIT 10
      SQL
        break unless @active.call
        kind, id, revision = change.values_at("kind", "resource_id", "revision")
        next if kind == "media" && reading == id
        record = nil
        unless revision == "excluded"
          next if now < @refresh_after
          if kind == "media" && now < @library.transcripts_after
            postpone(kind, id, @library.transcripts_after)
            next
          end
          record = refresh(kind, id, now)
          next if kind == "media" && reading == id
        end
        pending = @apply.call(kind, id, record) == :retry_artwork ? 2 : 0
        @library.run("UPDATE changes SET pending=? WHERE kind=? AND resource_id=?", pending, kind, id)
      rescue Deferred
        next
      rescue Catalog::Throttled => error
        postpone(kind, id, error.retry_at)
      rescue Catalog::NotFound
        # Only an explicit exclusion can mark a saved record unavailable.
        postpone(kind, id, now + DAY)
      rescue *DownloadSpace::FULL
        raise
      rescue *ERRORS => error
        warn "Catalog #{kind} #{id}: #{error.class}"
        postpone(kind, id, now + 300)
      end
    end

    def refresh(kind, id, now)
      @refresh_after = now + 1
      @catalog.manifest(kind, id, refresh: true)
    rescue Catalog::Throttled => error
      @refresh_after = error.retry_at
      @library.set("refresh_after", @refresh_after)
      raise Deferred
    end

    def postpone(kind, id, until_time)
      @library.run("UPDATE changes SET retry_at=? WHERE kind=? AND resource_id=?", until_time, kind, id)
    end
  end
end
