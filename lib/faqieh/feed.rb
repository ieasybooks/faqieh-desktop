module Faqieh
  class Feed
    ROOT = "/desktop/v1/changes"
    DAY = 86_400
    ERRORS = [*Catalog::TRANSPORT, Catalog::Failure, JSON::ParserError, KeyError, ArgumentError].freeze

    Deferred = Class.new(StandardError)
    attr_reader :status
    attr_accessor :reading

    def initialize(library, catalog, active:, &apply)
      @library, @catalog, @active, @apply = library, catalog, active, apply
      @retry_at = 0
      @refresh_after = @library.get("refresh_after").to_f
      @status = "idle"
    end

    def request
      @status = "checking"
      @requested = true
      @retry_at = 0
    end

    def tick(now = Time.now.to_f)
      return unless @active.call && now >= @retry_at
      checkpoint = @library.get("checkpoint")
      return unless checkpoint || @requested
      if @requested
        @library.run("UPDATE changes SET retry_at=0 WHERE pending=1")
      end
      if @requested || now >= @library.get("checked_at").to_i + DAY
        @requested = false
        @status = "checking"
        receive(checkpoint.to_i)
        @library.set("checked_at", now)
      end
      drain(now)
      @status = @library.first("SELECT 1 FROM changes WHERE pending=1") ? "pending" : "idle"
    rescue Errno::ENOSPC
      raise
    rescue *ERRORS => e
      warn "Catalog check: #{e.class}"
      @status = "error"
      @retry_at = now + 300
    end

    private

    def receive(checkpoint)
      index = @catalog.json(ROOT)
      raise Catalog::Failure unless index.fetch("version") == 1
      latest = index.fetch("latest")
      return if latest < checkpoint
      return match(index.fetch("current", [])) if latest == checkpoint
      if !@library.first("SELECT 1 FROM media LIMIT 1") && !@library.first("SELECT 1 FROM playlists LIMIT 1")
        @library.set("checkpoint", latest)
      elsif checkpoint < index.fetch("earliest")
        after = 0
        loop do
          page = @catalog.json("#{ROOT}/snapshot?checkpoint=#{latest}&after=#{after}")
          raise Catalog::Failure unless page["checkpoint"] == latest
          match(page.fetch("changes"))
          cursor = page["after"]
          break unless cursor
          raise Catalog::Failure unless cursor > after
          after = cursor
        end
        @library.set("checkpoint", latest)
      else
        index.fetch("editions").each do |id|
          next if id <= checkpoint
          page = @catalog.json("#{ROOT}/#{Integer(id)}")
          raise Catalog::Failure unless page["id"] == id
          match(page.fetch("changes"))
          @library.set("checkpoint", id)
        end
      end
      match(index.fetch("current", []))
    end

    # Only matching IDs enter the journal. Replaying a page after interruption
    # leaves acknowledged revisions alone, including failures awaiting retry.
    def match(changes)
      changes.each_slice(1000) do |rows|
        @library.run(<<~SQL, JSON.generate(rows))
          INSERT INTO changes(kind,resource_id,revision)
          SELECT value->>0,value->>1,value->>2 FROM json_each(?)
          WHERE ((value->>0)='media' AND EXISTS (SELECT 1 FROM media WHERE id=(value->>1)))
             OR ((value->>0)='playlist' AND EXISTS (SELECT 1 FROM playlists WHERE id=(value->>1)))
          ON CONFLICT(kind,resource_id) DO UPDATE SET revision=excluded.revision,pending=1,retry_at=0
          WHERE changes.revision<>excluded.revision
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
        @apply.call(kind, id, record)
        @library.run("UPDATE changes SET pending=0 WHERE kind=? AND resource_id=?", kind, id)
      rescue Deferred
        next
      rescue Catalog::Throttled => error
        postpone(kind, id, error.retry_at)
      rescue Errno::ENOSPC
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
