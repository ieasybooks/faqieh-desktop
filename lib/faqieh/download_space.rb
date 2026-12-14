module Faqieh
  class DownloadSpace
    HEADROOM = 16 * 1024 * 1024
    RESERVE = 1024 * 1024
    FULL = [Errno::ENOSPC, SQLite3::FullException].freeze

    def initialize(library, device)
      @library, @device = library, device
      @directory = library.directory
      return unless @directory
      @reserve = File.join(@directory, "queue.reserve")
      @marker = File.join(@directory, "queue.paused")
      @held = File.exist?(@marker)
      persist if @held && !library.read_only?
    end

    def held? = @held

    def shortfall(needed)
      missing = needed - @device.free_bytes(@directory)
      return missing if missing.positive?
      [missing + HEADROOM + (File.exist?(@reserve) ? 0 : RESERVE), 0].max
    end

    private def available
      @checked = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @free = @device.free_bytes(@directory)
    end

    def before_transfer(remaining)
      unless File.exist?(@reserve)
        File.open(@reserve, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.binmode
          file.write("\0" * RESERVE)
          file.fsync
        end
      end
      available
      consume(0, remaining)
    end

    def consume(bytes, remaining)
      # Account for our own writes between OS queries, including on Windows
      # where querying the drive starts a separate process.
      available if Process.clock_gettime(Process::CLOCK_MONOTONIC) - @checked >= 5
      raise Errno::ENOSPC if @free < remaining + HEADROOM
      @free -= bytes
    end

    def pause(id = nil)
      @held = true
      @partial = id
      FileUtils.rm_f(@reserve)
      File.open(@marker, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:fsync) unless File.exist?(@marker)
      persist
    end

    def persist
      @library.transaction do
        if @partial
          bytes = File.size?(@library.partial(@partial))
          @library.run("UPDATE media SET bytes=? WHERE id=? AND state='queued'", bytes, @partial) if bytes
        end
        @library.run("UPDATE media SET state='space' WHERE state='queued'")
        @library.run("UPDATE media SET transcript_failed=1 WHERE transcript_failed=2")
      end
      File.unlink(@marker) if File.exist?(@marker)
      @partial = nil
      @held = false
    rescue *FULL
      # A very large queue may need more journal space than the reserve.
      # Keep the marker until the pause can be written to both databases.
      @held = true
    end
  end
end
