require "digest"
require "base64"
require_relative "catalog"
require_relative "library"

module Faqieh
  class Downloads
    Interrupted = Class.new(StandardError)
    attr_reader :library

    def initialize(library, catalog, active:)
      @library, @catalog, @active = library, catalog, active
      @guard = Mutex.new
      @idle = ConditionVariable.new
      @stopping = false
    end

    def start
      @thread = Thread.new do
        loop do
          break if @stopping
          work = ready? && next_job
          if work
            if work["saved_at"]
              transcripts(JSON.parse(work.fetch("metadata")))
            else
              transfer(work)
            end
          else
            wait_for_work
          end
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
      @thread&.join
    end

    def wake = @guard.synchronize { @idle.broadcast }
    def ready? = !@stopping && !library.read_only? && @active.call

    def add(id)
      record = @catalog.manifest("media", id)
      raise ArgumentError unless record["audio"]
      library.enqueue(record)
      wake
    end

    def control(action, id)
      @guard.synchronize do
        row = library.item(id)
        return unless row
        case action
        when "cancel", "remove"
          return if row["saved_at"] && action == "cancel"
          library.run("DELETE FROM media WHERE id=?", id)
          FileUtils.rm_f([library.partial(id), library.audio(row), *%w[ar en].map { library.transcript(id, it) }])
        when "pause"
          library.run("UPDATE media SET state='paused' WHERE id=? AND saved_at IS NULL", id)
        when "resume"
          library.run("UPDATE media SET state='queued', attempts=0, retry_at=0 WHERE id=? AND saved_at IS NULL", id)
        else
          raise ArgumentError
        end
        @idle.broadcast
      end
    end

    def next_job
      library.first("SELECT * FROM media WHERE transcript_failed=2 LIMIT 1") ||
        library.first("SELECT * FROM media WHERE state='queued' AND retry_at<=? ORDER BY individual DESC,queued_at LIMIT 1", Time.now.to_f)
    end

    def transfer(row)
      id = row.fetch("id")
      FileUtils.mkdir_p(library.folder(id))
      check(row)
      record = @catalog.manifest("media", id)
      source = record.fetch("audio")
      raise Catalog::Failure, "Audio no longer available" unless source
      fetch_audio(row, source)
      transcripts(record)
    rescue Interrupted
      # A queued row is resumable after process exit, drive loss or an outage.
    rescue Errno::ENOSPC
      library.run("UPDATE media SET state='space' WHERE id=? AND state='queued'", id)
    rescue *Catalog::TRANSPORT, Catalog::Failure, KeyError, ArgumentError, JSON::ParserError => error
      warn "Download #{id}: #{error.class}"
      return unless ready?
      attempts = row.fetch("attempts") + 1
      library.run("UPDATE media SET attempts=?, retry_at=?, state=? WHERE id=? AND state='queued'",
                  attempts, Time.now.to_f + 2**attempts, attempts >= 4 ? "failed" : "queued", id)
    end

    def transcripts(record)
      id = record.fetch("id")
      success = true
      record.fetch("transcripts").each do |lang, revision|
        next if library.first("SELECT 1 FROM transcripts WHERE media_id=? AND language=? AND revision=?", id, lang, revision)
        attempts = 0
        begin
          raise Interrupted unless ready? && library.saved(id)
          segments = @catalog.segments(id, lang)
          @guard.synchronize do
            raise Interrupted unless library.saved(id)
            library.index(id, lang, segments, revision)
          end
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

    def fetch_audio(row, source)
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
        if response.code == "200"
          offset = 0
        elsif response.code != "206" || offset.zero? || response["ETag"] != tag ||
              response["Content-Range"] != "bytes #{offset}-#{total - 1}/#{total}"
          library.run("UPDATE media SET etag=NULL WHERE id=?", id)
          raise Catalog::Failure, "Source identity changed"
        end
        raise Catalog::Failure unless response.content_type.to_s.start_with?("audio/") && response.content_length == total - offset
        file = @guard.synchronize do
          check(row)
          library.run("UPDATE media SET etag=?,bytes=?,total=?,checksum=? WHERE id=?", response["ETag"], offset, total, source["checksum"], id)
          File.open(path, offset.positive? ? "ab" : "wb")
        end
        begin
          reported = offset
          response.read_body do |bytes|
            check(row)
            file.write(bytes)
            if file.pos - reported >= 262_144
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
        library.complete(id, digest)
      end
    end
  end
end
