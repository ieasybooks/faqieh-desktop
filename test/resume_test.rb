require_relative "test_helper"

class ResumeTest < DesktopTest
  Response = Data.define(:code, :content_length, :headers, :payload) do
    def content_type = "audio/webm"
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
    @source.transcript = assert_raises(Faqieh::Catalog::Throttled) { catalog.segments(1, "ar") }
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

  def test_no_automatic_restart_when_sqlite_could_not_record_the_space_pause
    @source.reply = Class.new(Response) { def read_body = raise(Errno::ENOSPC) }
      .new("206", 5, {"ETag" => '"original"', "Content-Range" => "bytes 3-7/8"}, "")
    @library.define_singleton_method(:transaction) { raise SQLite3::FullException }
    @queue.transfer(@library.item(1))
    assert_nil @queue.next_job
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    queue = Faqieh::Downloads.new(@library, @source, active: -> { true })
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
