require "digest"
require "base64"
require_relative "catalog"
require_relative "device"
require_relative "library"
require_relative "download_space"
require_relative "feed"

module Faqieh
  class Downloads
    Interrupted = Class.new(StandardError)
    class NoSpace < StandardError
      attr_reader :shortfall
      def initialize(shortfall)
        @shortfall = shortfall
      end
    end

    attr_reader :library, :feed

    def initialize(library, catalog, active:, device: Device)
      @library, @catalog, @active = library, catalog, active
      @space = DownloadSpace.new(library, device)
      @feed = Feed.new(library, catalog, active: method(:ready?), &method(:apply_change))
      @covers = Queue.new
      @guard = Mutex.new
      @idle = ConditionVariable.new
      @stopping = false
    end

    def start
      @thread = Catalog.worker do
        loop do
          break if @stopping
          if held?
            wait_for_work
            @guard.synchronize { @space.persist if held? && !@stopping }
            next
          end
          next if library.rebuild_batch || library.backfill_arabic_index
          if ready? && !@covers.empty?
            library.artwork("playlist", @covers.pop, @catalog)
            next
          end
          work = ready? && next_job
          if work
            if work["saved_at"]
              transcripts(JSON.parse(work.fetch("metadata")))
            else
              transfer(work)
            end
          else
            feed.tick if ready?
            wait_for_work
          end
        rescue *DownloadSpace::FULL
          @guard.synchronize { @space.pause }
          wait_for_work
        rescue SQLite3::Exception, SystemCallError => error
          warn "Library unavailable: #{error.class}"
          wait_for_work
        end
      end
    end

    def wait_for_work
      @guard.synchronize { @idle.wait(@guard, 1) unless @stopping }
    end

    def stop
      @stopping = true
      wake
      Catalog.stop(@thread)
    end

    def wake = @guard.synchronize { @idle.broadcast }
    def held? = @space.held?
    def ready? = !@stopping && !held? && !library.read_only? && @active.call && library.mounted?

    def add(record)
      id = record.fetch("id")
      raise ArgumentError unless record["audio"]
      @guard.synchronize do
        check_space(record.dig("audio", "bytes")) unless library.item(id)
        library.enqueue(record)
        library.reconcile(id)
        @idle.broadcast
      end
    end

    def offer(record, confirmation = nil)
      id = record.fetch("id")
      @guard.synchronize do
        offer = library.describe_batch(record)
        key = Digest::SHA256.hexdigest(JSON.generate([id, offer, record["media"].map { [it["id"], it.dig("audio", "checksum")] }]))
        return offer.merge(confirmation: key) unless key == confirmation
        check_space(offer.fetch(:bytes))
        library.store_playlist(record, confirm: true)
        @covers << record.slice("id", "image") if record["image"]
        @idle.broadcast
      end
      {accepted: true}
    end

    def removal(ids, list_id, confirmation)
      @guard.synchronize do
        ids = library.removable(list_id) if list_id
        details = library.removal(ids, list_id)
        key = Digest::SHA256.hexdigest(JSON.generate([ids, list_id, details]))
        return details.merge(confirmation: key) unless key == confirmation
        library.remove(ids, list_id)
        {accepted: true}
      end
    end

    def check_space(needed)
      shortfall = @space.shortfall(needed + library.queued_bytes)
      raise NoSpace, shortfall if shortfall.positive?
    end

    def control(action, id, list: false, owner: nil)
      @guard.synchronize do
        @space.persist if held?
        raise NoSpace, DownloadSpace::HEADROOM if held?
        if action == "resume"
          needed = library.remaining_bytes(id, list:)
          check_space(needed)
        end
        if list
          library.control_list(id, action)
        elsif action == "retry_text"
          library.run("UPDATE media SET transcript_failed=2 WHERE id=? AND saved_at IS NOT NULL", id)
        else
          library.change_request(id, action, owner:)
        end
        @idle.broadcast
      end
    end

    def pending?
      return false if held?
      !!library.first("SELECT 1 FROM media WHERE state='queued' LIMIT 1") ||
        !!library.first("SELECT 1 FROM media WHERE transcript_failed=2 LIMIT 1")
    end

    def next_job(now = Time.now.to_f)
      return if held?
      if now >= library.transcripts_after
        text = library.first("SELECT * FROM media WHERE transcript_failed=2 LIMIT 1")
        return text if text
      end
      library.first("SELECT * FROM media WHERE state='queued' AND retry_at<=? ORDER BY individual DESC,queued_at LIMIT 1", now)
    end

    def apply_change(kind, id, record)
      @guard.synchronize do
        raise Catalog::Offline unless ready?
        if kind == "playlist"
          return unless library.playlist(id)
          return library.run("UPDATE playlists SET excluded=1 WHERE id=?", id) unless record
          library.store_playlist(record, confirm: false)
        else
          return unless library.item(id)
          return library.run("UPDATE media SET excluded=1 WHERE id=?", id) unless record
          library.update_metadata(record)
        end
      end
      return if kind == "media" && !library.saved(id)
      raise Catalog::Failure if kind == "media" && !transcripts(record, correcting: true)
      library.artwork(kind, record, @catalog)
    end

    def transfer(row)
      id = row.fetch("id")
      check(row)
      FileUtils.mkdir_p(library.folder(id))
      record = @catalog.manifest("media", id)
      source = record.fetch("audio")
      raise Catalog::Failure, "Audio no longer available" unless source
      fetch_audio(row, record)
      transcripts(record)
      library.artwork("media", record, @catalog) if ready? && library.saved(id)
    rescue Catalog::Throttled => error
      library.run("UPDATE media SET retry_at=? WHERE id=? AND state='queued'", error.retry_at, id)
    rescue Interrupted
      # A queued row is resumable after process exit, drive loss or an outage.
    rescue *DownloadSpace::FULL
      @guard.synchronize { @space.pause(id) }
    rescue Device::SpaceUnavailable, *Catalog::TRANSPORT, Catalog::Failure, KeyError, ArgumentError, JSON::ParserError => error
      warn "Download #{id}: #{error.class}"
      return unless ready?
      attempts = row.fetch("attempts") + 1
      library.run("UPDATE media SET attempts=?, retry_at=?, state=? WHERE id=? AND state='queued'",
                  attempts, Time.now.to_f + 2**attempts, attempts >= 4 ? "failed" : "queued", id)
    end

    def transcripts(record, correcting: false)
      id = record.fetch("id")
      success = true
      record.fetch("transcripts").each do |lang, revision|
        next if library.first("SELECT 1 FROM transcripts WHERE media_id=? AND language=? AND revision=?", id, lang, revision)
        attempts = 0
        begin
          raise Interrupted unless ready? && library.saved(id)
          return false if Time.now.to_f < library.transcripts_after
          segments = @catalog.segments(id, lang)
          @guard.synchronize do
            raise Interrupted unless ready? && library.saved(id)
            raise Feed::Deferred if correcting && feed.reading == id
            library.index(id, lang, segments, revision)
          end
        rescue Catalog::Throttled => error
          # Rails shares a full-transcript quota across media and languages.
          library.set("transcripts_after", error.retry_at)
          raise if correcting
          return false
        rescue *DownloadSpace::FULL
          raise
        rescue *Catalog::TRANSPORT, Catalog::Failure, JSON::ParserError, KeyError, ArgumentError, Interrupted
          attempts += 1
          retry if attempts < 3 && ready? && library.saved(id)
          success = false
        end
      end
      library.run("UPDATE media SET transcript_failed=? WHERE id=?", success ? 0 : 1, id) if ready?
      success
    end

    private

    def check(row)
      current = library.item(row["id"])
      raise Interrupted unless ready? && current && current["state"] == "queued" && current["queued_at"] == row["queued_at"]
    end

    def fetch_audio(row, record)
      source = record.fetch("audio")
      id = row.fetch("id")
      total = source.fetch("bytes")
      path = library.partial(id)
      offset = File.size?(path) || 0
      tag = row["etag"]
      same = row["checksum"] == source["checksum"] && total == row["total"] && tag&.match?(/\A"[^"]+"\z/)
      offset = 0 unless same && offset < total
      uri = URI(source.fetch("url"))
      request = Net::HTTP::Get.new(uri)
      if offset.positive?
        request["Range"] = "bytes=#{offset}-"
        request["If-Range"] = tag
      end
      @catalog.request(uri, request) do |response|
        raise Catalog::Throttled.new(response["Retry-After"]) if response.code == "429"
        if response.code == "200"
          offset = 0
        elsif response.code != "206" || offset.zero? || response["ETag"] != tag ||
              response["Content-Range"] != "bytes #{offset}-#{total - 1}/#{total}"
          library.run("UPDATE media SET etag=NULL WHERE id=?", id)
          raise Catalog::Failure, "Source identity changed"
        end
        raise Catalog::Failure unless response.content_type.to_s.start_with?("audio/") && response.content_length == total - offset
        @space.before_transfer(total - offset)
        file = @guard.synchronize do
          check(row)
          library.run("UPDATE media SET etag=?,bytes=?,total=?,checksum=? WHERE id=?", response["ETag"], offset, total, source["checksum"], id)
          File.open(path, offset.positive? ? "ab" : "wb")
        end
        begin
          reported = offset
          Catalog.read_body(response) do |bytes|
            check(row)
            @space.consume(bytes.bytesize, total - file.pos)
            file.write(bytes)
            if file.pos - reported >= 1_048_576
              file.flush
              reported = file.pos
              library.run("UPDATE media SET bytes=? WHERE id=? AND queued_at=?", reported, id, row["queued_at"])
            end
          end
          file.fsync
        ensure
          file.close
        end
      end
      check(row)
      raise EOFError unless File.size(path) == total
      if source["checksum"] && Digest::MD5.file(path).base64digest != source["checksum"]
        FileUtils.rm_f(path)
        raise Catalog::Failure, "Checksum mismatch"
      end
      digest = Digest::SHA256.file(path).hexdigest
      @guard.synchronize do
        check(row)
        File.rename(path, library.audio(row))
        library.complete(id, digest, record)
      end
    end
  end
end
