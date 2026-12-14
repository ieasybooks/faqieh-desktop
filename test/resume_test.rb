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
