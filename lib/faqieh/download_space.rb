module Faqieh
  class DownloadSpace
    HEADROOM = 16 * 1024 * 1024
    RESERVE = 1024 * 1024
    FULL = [Errno::ENOSPC, SQLite3::FullException, (Errno::EDQUOT if defined?(Errno::EDQUOT))].compact.freeze

    def self.write_blocks(file, bytes)
      file.binmode
      chunk = "\0" * RESERVE
      (bytes / RESERVE).times { file.write(chunk) }
      file.fsync
    end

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

    def before_transfer(remaining, reclaimable: 0)
      unless File.exist?(@reserve)
        File.open(@reserve, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          DownloadSpace.write_blocks(file, RESERVE)
        end
      end
      available
      @free += reclaimable
      consume(0, remaining)
    end

    def consume(bytes, remaining)
      available if Process.clock_gettime(Process::CLOCK_MONOTONIC) - @checked >= 5
      raise Errno::ENOSPC if @free < remaining + HEADROOM
      @free -= bytes
    end

    def pause(id = nil)
      @held = true
      @partial = id
      FileUtils.rm_f(@reserve)
      begin
        File.open(@marker, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:fsync) unless File.exist?(@marker)
      rescue *FULL
        # Indexing may fill the disk before the first transfer creates a reserve.
      end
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
    rescue *FULL, SQLite3::IOException
      # A very large queue may need more journal space than the reserve.
      # Keep the marker until the pause can be written to both databases.
      @held = true
    end
  end
end
