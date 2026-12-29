require_relative "test_helper"

class ResumeTest < DesktopTest
  Response = Data.define(:code, :content_length, :headers, :payload) do
    def content_type = headers.fetch("Content-Type", "audio/webm")
    def [](name) = headers[name]
    def read_body = yield(payload)
  end

  class Source
    attr_reader :requests
    attr_accessor :reply, :transcript
    def initialize(record)
      @record, @requests = record, []
    end
    def manifest(*) = @record
    def segments(*)
      raise transcript if transcript.is_a?(Exception)
      transcript || raise(Faqieh::Catalog::Failure)
    end
    def request(_url, request)
      @requests << request
      yield reply
    end
  end

  def setup
    super
    @record = media(1)
    @source = Source.new(@record)
    @queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
    @library.enqueue(@record)
    @library.run("UPDATE media SET etag=?,bytes=3", '"original"')
    FileUtils.mkdir_p(@library.folder(1))
    File.write(@library.partial(1), "abc")
  end

  def test_resumed_partial_needs_only_the_missing_bytes_during_the_first_write
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| Faqieh::DownloadSpace::HEADROOM + 5 }
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    queue.transfer(queue.next_job)
    assert_equal "bytes=3-", @source.requests.last["Range"]
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
  end

  def test_a_cancelled_transfers_late_error_does_not_fail_its_replacement
    @library.run("UPDATE media SET attempts=3")
    queue, record = @queue, @record
    @source.define_singleton_method(:request) do |*|
      queue.control("cancel", 1)
      queue.add(record)
      raise EOFError
    end
    @queue.transfer(@queue.next_job)
    assert_equal ["queued", 0, 0], @library.item(1).values_at("state", "attempts", "retry_at")
  end

  def test_retry_refreshes_the_manifest_after_a_throttled_correction
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    @source.transcript = Faqieh::Catalog::Throttled.new("60")
    @queue.transfer(@queue.next_job)
    assert_nil @queue.next_job
    @record["transcripts"] = {"en" => "corrected"}
    @library.set("transcripts_after", 0)
    @source.transcript = [segment(12, "Corrected text")]
    @queue.retry_transcripts(@queue.next_job)
    assert_equal "corrected", @library.transcript_revision(1, "en")
    assert_equal [12], @library.search("corrected").map { it["start"] }
    assert_equal 1, @source.requests.size
  end

  def test_catalog_refresh_cannot_relabel_a_partial_between_attempts
    @library.run("UPDATE media SET checksum=NULL")
    @record["audio"]["checksum"] = nil
    @record["audio_version"] = "second"
    @queue.apply_change("media", 1, @record)
    assert_equal "audio-1", JSON.parse(@library.item(1)["metadata"])["audio_version"]
    @source.reply = Response.new("200", 8, {"ETag" => '"second"'}, "BBBBBBBB")
    @queue.transfer(@library.item(1))
    assert_nil @source.requests.last["Range"]
    assert_equal "BBBBBBBB", File.read(@library.audio(@library.saved(1)))
  end

  def test_a_failed_truncate_cannot_relabel_an_old_partial_as_another_recording
    path = @library.partial(1)
    @library.run("UPDATE media SET checksum=NULL")
    @record["audio"]["checksum"] = nil
    @record["audio_version"] = "second"
    @source.reply = Response.new("200", 8, {"ETag" => '"second"'}, "BBBBBBBB")
    # A directory in place of the partial rejects open("wb") on every platform.
    File.rename(path, path + ".old")
    Dir.mkdir(path)
    @queue.transfer(@library.item(1))
    assert_equal '"original"', @library.item(1)["etag"]
    assert_equal "audio-1", JSON.parse(@library.item(1)["metadata"])["audio_version"]
    Dir.rmdir(path)
    File.rename(path + ".old", path)
    @queue.transfer(@library.item(1))
    assert_nil @source.requests.last["Range"]
    assert_equal "BBBBBBBB", File.read(@library.audio(@library.saved(1)))
  end

  def test_a_replacement_audio_format_restarts_the_transfer_and_uses_the_new_extension
    @record["audio"]["type"] = "audio/mpeg; codecs=mp3"
    @source.reply = Response.new("200", 8, {"ETag" => '"replacement"', "Content-Type" => "audio/mpeg"}, "abcdefgh")
    @queue.transfer(@library.item(1))
    assert_nil @source.requests.first["Range"]
    row = @library.saved(1)
    assert_equal "audio/mpeg", row["type"]
    assert_equal "abcdefgh", File.read(File.join(@library.folder(1), "audio.mp3"))
  end

  def test_metadata_throttle_stops_other_queued_audio_through_restart
    @library.enqueue(media(2))
    limited = Faqieh::Catalog::Throttled.new("90")
    @source.define_singleton_method(:manifest) { |*| raise limited }
    @queue.transfer(@queue.next_job)
    assert_nil @queue.next_job(limited.retry_at - 1)
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
    assert_nil queue.next_job(limited.retry_at - 1)
    assert_equal 1, queue.next_job(limited.retry_at)["id"]
    assert_empty @source.requests
  end

  def test_storage_throttle_only_postpones_that_file
    @library.enqueue(media(2))
    @source.reply = Response.new("429", 0, {"Retry-After" => "90"}, "")
    @queue.transfer(@queue.next_job)
    assert_equal 2, @queue.next_job["id"]
    assert_equal "abc", File.read(@library.partial(1))
  end

  def test_restarting_a_range_download_counts_the_existing_partial_only_once
    free = Faqieh::DownloadSpace::HEADROOM + 4
    device = Object.new
    device.define_singleton_method(:free_bytes) do |folder|
      free + (File.size?(File.join(folder, "queue.reserve")) ? 0 : Faqieh::DownloadSpace::RESERVE)
    end
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    @source.reply = Response.new("200", 8, {"ETag" => '"original"'}, "abcdefgh")
    queue.transfer(queue.next_job)
    assert_equal "space", @library.item(1)["state"]
    assert_equal "abc", File.read(@library.partial(1))
    free += 1
    queue.control("resume", 1)
    queue.transfer(queue.next_job)
    assert_equal "bytes=3-", @source.requests.last["Range"]
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
  end

  def test_pause_between_progress_checkpoints_needs_space_only_for_missing_bytes
    @library.run("UPDATE media SET bytes=0")
    @queue.control("pause", 1)
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| Faqieh::DownloadSpace::HEADROOM + Faqieh::DownloadSpace::RESERVE + 5 }
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    queue.control("resume", 1)
    assert_equal 3, queue.next_job["bytes"]
    assert_equal 5, @library.queued_bytes
  end

  def test_crash_after_rename_recovers_verified_audio_without_space_for_another_copy
    @record["audio"]["checksum"] = nil
    @source.reply = Response.new("200", 8, {"ETag" => '"original"'}, "abcdefgh")
    @library.define_singleton_method(:complete) { |*| raise Faqieh::Downloads::Interrupted }
    @queue.transfer(@queue.next_job)
    refute @library.saved(1)
    refute File.exist?(@library.partial(1))
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| Faqieh::DownloadSpace::HEADROOM }
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    queue.transfer(queue.next_job)
    assert_equal 1, @source.requests.size
    assert_equal Digest::SHA256.hexdigest("abcdefgh"), @library.saved(1)["digest"]
  end

  def test_an_unverified_file_of_the_right_size_is_not_recovered
    File.binwrite(@library.audio(@library.item(1)), "unusable")
    @source.reply = Response.new("429", 0, {"Retry-After" => "90"}, "")
    @queue.transfer(@queue.next_job)
    refute @library.saved(1)
    assert_equal 1, @source.requests.size
  end

  def test_wrong_response_format_never_replaces_the_partial_even_without_a_checksum
    @record["audio"]["checksum"] = nil
    @source.reply = Response.new("200", 8, {"Content-Type" => "audio/mpeg"}, "abcdefgh")
    @queue.transfer(@queue.next_job)
    assert_nil @library.saved(1)
    assert_equal "abc", File.read(@library.partial(1))
    @source.reply = Response.new("200", 8, {"Content-Type" => "Audio/WebM; codecs=opus"}, "abcdefgh")
    @queue.transfer(@queue.next_job(Time.now.to_f + 5))
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
  end

  def test_resume_and_failed_transcript_retry_do_not_repeat_audio
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    @queue.transfer(@library.item(1))
    assert_equal "bytes=3-", @source.requests.first["Range"]
    assert_equal '"original"', @source.requests.first["If-Range"]
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
    assert_equal 1, @library.saved(1)["transcript_failed"]
    @source.transcript = [segment(56, "أَحْمَد")]
    @queue.control("retry_text", 1)
    @queue.transcripts(@record)
    assert_equal 0, @library.saved(1)["transcript_failed"]
    assert_equal 1, @source.requests.length
    assert_equal %w[ar en], @library.search("احمد").map { it["language"] }.sort
  end

  def test_transcript_quota_survives_restart_while_other_audio_continues
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    @record["transcripts"]["ar"] = "new-edition"
    limited = Net::HTTPTooManyRequests.new("1.1", "429", "Busy")
    limited["Retry-After"] = "120"
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    catalog.define_singleton_method(:request) { |*| limited }
    @source.transcript = assert_raises(Faqieh::Catalog::Throttled) { catalog.segments(1, "ar", version: "audio-1", revision: "a1") }
    deadline = @source.transcript.retry_at
    @queue.transfer(@library.item(1))
    assert @library.saved(1)
    @library.enqueue(media(2))
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
    assert_equal 2, queue.next_job(deadline - 1)["id"]
    ready = queue.next_job(deadline)
    assert_equal 1, ready["id"]
    assert_equal @record["transcripts"], JSON.parse(ready.fetch("metadata"))["transcripts"]
    assert_equal 1, @source.requests.length
  end

  def test_low_space_holds_a_short_file_and_its_playlist_until_manual_resume
    @library.store_playlist({"id"=>9,"title"=>"Course","media"=>[1,2].map { media(it).merge("position"=>it) }}, confirm: true)
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| 5 * 1024 * 1024 }
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    queue.transfer(@library.item(1))
    rows = @library.queue.find { it["children"] }["children"]
    assert_equal %w[space space], rows.map { it["state"] }
    assert_equal [1,1], @library.cards([1,2]).values.map { it["playlist_owned"] }
    assert_equal "abc", File.read(@library.partial(1))
    assert_raises(Faqieh::Downloads::NoSpace) { queue.control("resume", 9, list: true) }
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
    assert_nil queue.next_job
    assert_equal 1, @library.queue.find { it["children"] }["paused"]
    queue.control("resume", 9, list: true)
    queue.transfer(queue.next_job)
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
    assert_equal 2, queue.next_job["id"]
  end

  def test_unavailable_volume_does_not_discard_the_partial_or_kill_the_transfer_worker
    @source.reply = Response.new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| raise Faqieh::Device::SpaceUnavailable }
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true }, device:)
    queue.transfer(queue.next_job)
    assert_equal "abc", File.read(@library.partial(1))
    assert_nil queue.next_job
    assert_equal 1, queue.next_job(Time.now.to_f + 5)["id"]
  end

  def test_indexing_can_resume_after_a_failed_pause_with_no_downloads_to_control
    @queue.control("cancel", 1)
    assert_empty @library.queue
    full = true
    blocked, indexed = Queue.new, Queue.new
    @library.define_singleton_method(:rebuild_batch) do
      raise Errno::ENOSPC if full
      indexed << true
      false
    end
    @library.define_singleton_method(:transaction) do |&block|
      if full
        blocked << true
        raise SQLite3::FullException
      end
      super(&block)
    end
    @queue.start
    Timeout.timeout(5) do
      blocked.pop
      assert @queue.held?
      full = false
      @queue.wake
      indexed.pop
    end
    refute @queue.held?
  ensure
    @queue.stop
  end

  def test_sqlite_io_errors_pause_downloads_only_on_confirmed_space_failures
    before = Dir.children(@library.directory).sort
    refute @library.full_after_io_error?
    assert_equal before, Dir.children(@library.directory).sort
    @library.define_singleton_method(:probe_write) { raise Errno::EIO }
    refute @library.full_after_io_error?
    quota = defined?(Errno::EDQUOT) ? Errno::EDQUOT : Errno::ENOSPC
    @library.define_singleton_method(:probe_write) { raise quota }
    @library.define_singleton_method(:rebuild_batch) { raise SQLite3::IOException }
    paused = Queue.new
    @queue.define_singleton_method(:wait_for_storage) { |*args| paused << true; super(*args) }
    @queue.start
    Timeout.timeout(5) { paused.pop }
    assert_equal "space", @library.item(1)["state"]
    assert_equal "abc", File.read(@library.partial(1))
  ensure
    @queue.stop
  end

  def test_the_windows_fallback_uses_available_headroom_and_tolerates_an_unknown_quota
    device = Faqieh::Device
    original = device.method(:free_bytes)
    available = Faqieh::DownloadSpace::HEADROOM
    device.define_singleton_method(:free_bytes) do |_|
      raise Faqieh::Device::SpaceUnavailable unless available
      available
    end
    refute @library.send(:below_headroom?)
    available -= 1
    assert @library.send(:below_headroom?)
    available = nil
    refute @library.send(:below_headroom?)
  ensure
    device.define_singleton_method(:free_bytes, original)
  end

  def test_a_rollback_can_free_a_page_without_freeing_the_download_reserve
    file = Object.new
    file.define_singleton_method(:binmode) {}
    file.define_singleton_method(:write) { |bytes| raise Errno::ENOSPC if bytes.bytesize > 64 * 1024 }
    file.define_singleton_method(:fsync) {}
    @library.define_singleton_method(:probe_write) { |&probe| probe.call(file) }
    assert @library.full_after_io_error?
  end

  def test_a_rollback_can_free_the_reserve_without_freeing_indexing_headroom
    file = Object.new
    written = 0
    file.define_singleton_method(:binmode) {}
    file.define_singleton_method(:write) do |bytes|
      written += bytes.bytesize
      raise Errno::ENOSPC if written > 2 * Faqieh::DownloadSpace::RESERVE
    end
    @library.define_singleton_method(:probe_write) { |&probe| probe.call(file) }
    assert @library.full_after_io_error?
  end

  def test_explicit_work_during_the_quota_probe_prevents_a_storage_wait
    probing = Queue.new
    release = Queue.new
    retried = Queue.new
    @library.define_singleton_method(:rebuild_batch) { raise SQLite3::IOException }
    @library.define_singleton_method(:full_after_io_error?) do
      probing << true
      release.pop
      false
    end
    @queue.define_singleton_method(:wait_for_storage) do |_, generation|
      super(300, generation)
      retried << true
    end
    capture_io do
      @queue.start
      assert probing.pop(timeout: 3)
      @queue.retry_storage
      release << true
      assert retried.pop(timeout: 3)
    ensure
      release << true
      @queue.stop
    end
  end

  def test_persistent_sqlite_io_errors_back_off_until_a_successful_batch
    count = 0
    @library.define_singleton_method(:rebuild_batch) do
      count += 1
      raise SQLite3::IOException unless count == 12
      true
    end
    @library.define_singleton_method(:full_after_io_error?) { false }
    delays = Queue.new
    @queue.define_singleton_method(:wait_for_storage) do |delay, generation|
      delays << delay
      super(300, generation) if count > 12
    end
    capture_io do
      @queue.start
      actual = Timeout.timeout(5) { Array.new(12) { delays.pop } }
      assert_equal [1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300, 1], actual
    ensure
      @queue.stop
    end
  end

  def test_no_automatic_restart_when_sqlite_could_not_record_the_space_pause
    interrupted_pause(SQLite3::FullException)
  end

  def test_an_io_error_while_persisting_the_pause_leaves_the_marker_for_reopen
    interrupted_pause(SQLite3::IOException)
  end

  def test_an_automatic_rollback_preserves_the_original_io_error
    error = assert_raises(SQLite3::IOException) do
      @library.transaction do
        @library.run("UPDATE media SET bytes=0")
        @library.run("ROLLBACK")
        raise SQLite3::IOException, "quota"
      end
    end
    assert_equal "quota", error.message
    assert_equal 3, @library.item(1)["bytes"]
  end

  def interrupted_pause(error)
    @source.reply = Class.new(Response) { def read_body = raise(Errno::ENOSPC) }
      .new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "")
    @library.define_singleton_method(:transaction) { raise error }
    @queue.transfer(@library.item(1))
    assert_nil @queue.next_job
    assert @queue.held?
    assert File.exist?(File.join(@library.directory, "queue.paused"))
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
    refute queue.held?
    refute File.exist?(File.join(@library.directory, "queue.paused"))
    assert_nil queue.next_job
    assert_equal "space", @library.item(1)["state"]
    assert_equal "abc", File.read(@library.partial(1))
  end

  def test_mismatched_source_cannot_be_concatenated
    @source.reply = Response.new("206", 5, {"ETag" => '"different"', "Content-Range" => "bytes 3-7/8"}, "defgh")
    @queue.transfer(@library.item(1))
    assert_nil @library.saved(1)
    @source.reply = Response.new("200", 8, {"ETag" => '"different"'}, "wrong___")
    @queue.transfer(@library.item(1))
    assert_nil @source.requests.last["Range"]
    assert_nil @library.saved(1)
    refute File.exist?(@library.partial(1))
  end

  def test_an_outage_keeps_the_partial_while_cancelling_removes_it
    @queue.stop
    @queue.transfer(@library.item(1))
    assert_equal "abc", File.read(@library.partial(1))
    assert_equal "queued", @library.item(1)["state"]
    @queue.control("cancel", 1)
    refute File.exist?(@library.partial(1))
    assert_nil @library.item(1)
  end
end
