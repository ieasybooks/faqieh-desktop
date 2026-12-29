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

    attr_reader :library, :feed, :damaged

    def initialize(library, catalog, active:, device: Device)
      @library, @catalog, @active = library, catalog, active
      @space = DownloadSpace.new(library, device)
      @feed = Feed.new(library, catalog, active: method(:ready?), &method(:apply_change))
      @covers = Queue.new
      @guard = Mutex.new
      @idle = ConditionVariable.new
      @work_generation = 0
      @stopping = false
    end

    def start
      @thread = Catalog.worker do
        delay = 1
        loop do
          break if @stopping
          generation = @guard.synchronize { @work_generation }
          work_once
          delay = 1
        rescue *DownloadSpace::FULL
          @guard.synchronize { @space.pause }
          wait_for_work
        rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
          # Storage polls from outside this worker, so it can safely join us
          # before closing the catalog and offering recovery.
          @damaged = true
          break
        rescue SQLite3::Exception, SystemCallError => error
          if error.is_a?(SQLite3::IOException) && library.full_after_io_error?
            @guard.synchronize { @space.pause }
          else
            warn "Library unavailable: #{error.class}"
          end
          if error.is_a?(SQLite3::IOException)
            wait_for_storage(delay, generation)
            delay = [delay * 2, 300].min
          else
            wait_for_work
          end
        end
      end
    end

    private def work_once
      if held?
        wait_for_work
        @guard.synchronize { @space.persist if held? && !@stopping }
        return
      end
      return if library.rebuild_batch || library.backfill_arabic_index
      if ready? && !@covers.empty?
        library.artwork("playlist", @covers.pop, @catalog)
        return
      end
      work = ready? && next_job
      if work
        work["saved_at"] ? retry_transcripts(work) : transfer(work)
      else
        feed.tick if ready?
        wait_for_work
      end
    end

    # Periodic connectivity checks wake the queue too. A persistent disk
    # error should not cause another quota probe on every such wake.
    # New work can arrive during the quota probe, before the wait starts.
    private def wait_for_storage(delay, generation)
      @guard.synchronize do
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay
        while generation == @work_generation && !@stopping
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break unless remaining.positive?
          @idle.wait(@guard, remaining)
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
    rescue StandardError => error
      # Thread#join re-raises the worker's original exception. A failed,
      # already terminated worker cannot prevent a committed library switch.
      raise unless @thread && @thread.status.nil?
      warn "Download worker stopped: #{error.class}"
    end

    def wake = @guard.synchronize { @idle.broadcast }
    def retry_storage = @guard.synchronize { signal_work }

    private def signal_work
      @work_generation += 1
      @idle.broadcast
    end

    def held? = @space.held?
    def ready? = !@stopping && !held? && !library.read_only? && @active.call && library.mounted?

    def add(record)
      id = record.fetch("id")
      raise ArgumentError unless record["audio"]
      @guard.synchronize do
        check_space(record.dig("audio", "bytes")) unless library.item(id)
        library.enqueue(record)
        library.reconcile(id)
        signal_work
      end
    end

    def offer(record, confirmation = nil)
      id = record.fetch("id")
      @guard.synchronize do
        offer = library.describe_batch(record)
        check_space(offer.fetch(:bytes))
        key = Digest::SHA256.hexdigest(JSON.generate([id, offer, record.fetch("playlist_version")]))
        return offer.merge(confirmation: key) unless key == confirmation
        library.store_playlist(record, confirm: true)
        @covers << record.slice("id", "image") if record["image"]
        signal_work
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
        signal_work
      end
    end

    def pending?
      return false if held?
      !!library.first("SELECT 1 FROM media WHERE state='queued' LIMIT 1") ||
        !!library.first("SELECT 1 FROM media WHERE transcript_failed=2 LIMIT 1")
    end

    def next_job(now = Time.now.to_f)
      return if held? || now < library.get("manifest_after").to_f
      if now >= library.transcripts_after
        text = library.first("SELECT * FROM media WHERE transcript_failed=2 AND id<>? LIMIT 1", feed.reading.to_i)
        return text if text
      end
      library.first("SELECT * FROM media WHERE state='queued' AND retry_at<=? ORDER BY individual DESC,queued_at LIMIT 1", now)
    end

    def apply_change(kind, id, record)
      refresh_text = @guard.synchronize do
        raise Catalog::Offline unless ready?
        if kind == "playlist"
          return unless library.playlist(id)
          return library.run("UPDATE playlists SET excluded=1 WHERE id=?", id) unless record
          library.store_playlist(record, confirm: false)
          false
        else
          return unless library.item(id)
          return library.run("UPDATE media SET excluded=1 WHERE id=?", id) unless record
          raise Feed::Deferred if feed.reading == id
          library.update_metadata(record)
        end
      end
      return if kind == "media" && !library.saved(id)
      raise Catalog::Failure if refresh_text && !transcripts(record, correcting: true)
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
      transcripts(record, queued_at: row["queued_at"])
      library.artwork("media", record, @catalog) if ready? && library.saved(id)
    rescue Catalog::Throttled => error
      library.set("manifest_after", error.retry_at)
    rescue Interrupted
      # A queued row is resumable after process exit, drive loss or an outage.
    rescue *DownloadSpace::FULL
      @guard.synchronize { @space.pause(id) if library.item(id)&.fetch("queued_at") == row["queued_at"] }
    rescue Device::SpaceUnavailable, *Catalog::TRANSPORT, Catalog::Failure, KeyError, ArgumentError, JSON::ParserError => error
      warn "Download #{id}: #{error.class}"
      return unless ready?
      attempts = row.fetch("attempts") + 1
      library.run("UPDATE media SET attempts=?, retry_at=?, state=? WHERE id=? AND state='queued' AND queued_at=?",
                  attempts, Time.now.to_f + 2**attempts, attempts >= 4 ? "failed" : "queued", id, row["queued_at"])
    end

    # After a throttle, restore or manual retry the saved manifest can be stale.
    # Reconcile it against the recording before requesting any more text.
    def retry_transcripts(row)
      id, queued_at = row.values_at("id", "queued_at")
      record = @catalog.manifest("media", id)
      @guard.synchronize do
        return unless ready? && library.saved(id)&.fetch("queued_at") == queued_at && feed.reading != id
        return unless library.update_metadata(record)
      end
      transcripts(record, correcting: true, queued_at:)
    rescue Feed::Deferred
      # The reader opened while the request was in flight.
    rescue Catalog::Throttled => error
      library.set("manifest_after", error.retry_at) unless record
    rescue *DownloadSpace::FULL
      raise
    rescue *Feed::ERRORS
      library.run("UPDATE media SET transcript_failed=1 WHERE id=? AND queued_at=?", id, queued_at) if ready?
    end

    def transcripts(record, correcting: false, queued_at: library.saved(record.fetch("id"))&.fetch("queued_at"))
      id = record.fetch("id")
      success = true
      record.fetch("transcripts").each do |lang, revision|
        next if library.first("SELECT 1 FROM transcripts WHERE media_id=? AND language=? AND revision=?", id, lang, revision)
        attempts = 0
        begin
          raise Interrupted unless ready? && library.saved(id)
          return false if Time.now.to_f < library.transcripts_after
          version = record["audio_version"]
          segments = @catalog.segments(id, lang, version:, revision:)
          @guard.synchronize do
            saved = library.saved(id)
            raise Interrupted unless ready? && saved && saved["queued_at"] == queued_at
            raise Catalog::VersionChanged unless JSON.parse(saved["metadata"])["audio_version"] == version
            raise Feed::Deferred if correcting && feed.reading == id
            library.index(id, lang, segments, revision)
          end
        rescue Catalog::VersionChanged
          success = false
          break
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
      library.run("UPDATE media SET transcript_failed=? WHERE id=? AND queued_at=?", success ? 0 : 1, id, queued_at) if ready?
      success
    end

    private

    def check(row)
      current = library.item(row["id"])
      raise Interrupted unless ready? && current && current["state"] == "queued" && current["queued_at"] == row["queued_at"]
    end

    def recover_audio(row, record)
      path = library.audio(row)
      return false unless row["digest"] || row["checksum"]
      return false unless File.file?(path) && !File.symlink?(path) && File.size(path) == row["total"]
      digest = Digest::SHA256.file(path).hexdigest
      return false if row["digest"] && row["digest"] != digest
      return false if row["checksum"] && Digest::MD5.file(path).base64digest != row["checksum"]
      @guard.synchronize do
        check(row)
        library.complete(row["id"], digest, record)
      end
      true
    end

    def fetch_audio(row, record)
      source = record.fetch("audio")
      id = row.fetch("id")
      type = Library.audio_type(source)
      total = source.fetch("bytes")
      path = library.partial(id)
      offset = File.size?(path) || 0
      tag = row["etag"]
      same = row["type"] == type && row["checksum"] == source["checksum"] && total == row["total"]
      same &&= record["audio_version"] && JSON.parse(row["metadata"])["audio_version"] == record["audio_version"] unless source["checksum"]
      return if same && recover_audio(row, record)
      offset = 0 unless same && offset < total && tag&.match?(/\A"[^"]+"\z/)
      uri = URI(source.fetch("url"))
      request = Net::HTTP::Get.new(uri)
      if offset.positive?
        request["Range"] = "bytes=#{offset}-"
        request["If-Range"] = tag
      end
      @catalog.request(uri, request) do |response|
        if response.code == "429"
          retry_at = Catalog::Throttled.new(response["Retry-After"]).retry_at
          library.run("UPDATE media SET retry_at=? WHERE id=? AND state='queued' AND queued_at=?", retry_at, id, row["queued_at"])
          raise Interrupted
        end
        if response.code == "200"
          offset = 0
        elsif response.code != "206" || offset.zero? || response["ETag"] != tag ||
              response["Content-Range"] != "bytes #{offset}-#{total - 1}/#{total}"
          library.run("UPDATE media SET etag=NULL WHERE id=? AND queued_at=?", id, row["queued_at"])
          raise Catalog::Failure, "Source identity changed"
        end
        raise Catalog::Failure unless Library.media_type(response.content_type) == type && response.content_length == total - offset
        # A full response replaces the partial file, even after a Range request.
        @space.before_transfer(total - offset, reclaimable: offset.zero? ? File.size?(path).to_i : 0)
        file = nil
        begin
          @guard.synchronize do
            check(row)
            # Discard the old recording before its replacement owns the partial.
            # A failed open or crash must never let a retry append B to A.
            file = File.open(path, offset.positive? ? "ab" : "wb")
            file.fsync if offset.zero?
            library.run(<<~SQL, type, response["ETag"], offset, total, source["checksum"], record["audio_version"], id)
              UPDATE media SET type=?,etag=?,bytes=?,total=?,checksum=?,digest=NULL,
                metadata=json_set(metadata,'$.audio_version',?) WHERE id=?
            SQL
          end
          # Ruby append mode can start at position zero until the first write.
          file.seek(0, IO::SEEK_END) if offset.positive?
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
          file&.close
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
        # Without a server checksum we need proof of completion across a crash after rename.
        library.run("UPDATE media SET digest=? WHERE id=?", digest, id) unless source["checksum"]
        File.rename(path, library.audio(row.merge("type" => type)))
        library.complete(id, digest, record)
      end
    end
  end
end
