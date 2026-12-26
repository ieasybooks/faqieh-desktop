require_relative "test_helper"

class StreamTest < Minitest::Test
  def stream(length: nil, offline: false, interrupt: false, method: "GET")
    source = Net::HTTPOK.new("1.1", "200", "OK")
    source["Content-Length"] = length.to_s if length
    source.define_singleton_method(:read_body) do |&read|
      read.call("abc")
      raise EOFError if interrupt
    end
    catalog = Object.new
    catalog.define_singleton_method(:offline?) { offline }
    catalog.define_singleton_method(:request) { |*, &block| block.call(source) }
    request = WEBrick::HTTPRequest.new(WEBrick::Config::HTTP)
    request.parse(StringIO.new("#{method} / HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP.merge(Logger: WEBrick::Log.new(File::NULL)))
    response.request_http_version = request.http_version
    response.request_method = method
    Faqieh::Stream.new(catalog).serve(URI("https://files.faqieh.com/test.webm"), request, response)
    wire = StringIO.new
    response.send_response(wire)
    [response.keep_alive?, wire.string.split("\r\n\r\n", 2).last]
  end

  def test_loopback_keeps_full_and_partial_lengths_and_resets_a_truncated_connection
    require_relative "../packaging/test_stream"
    server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    StreamFixture.mount(server, "a" * 40_000)
    thread = Thread.new { server.start }
    http = Net::HTTP.new("127.0.0.1", server.config[:Port], nil)
    http.max_retries = 0
    range = http.get("/test-stream", "Range" => "bytes=39000-")
    assert_equal ["206", 1000, "bytes 39000-39999/40000"], [range.code, range.content_length, range["Content-Range"]]
    assert_equal "a" * 1000, range.body
    response = http.get("/test-stream")
    assert_equal ["200", 40_000, 40_000], [response.code, response.content_length, response.body.bytesize]
    player = "/_desktop/audio/99001"
    change = "/test-stream-availability?offline="
    stream = "#{player}?source=stream&v=test-version"
    assert_equal "503", http.get("#{player}?v=unrelated").code
    assert_equal "409", http.get(change + "1").code
    assert_equal "503", http.get("#{player}?v=test-version").code
    assert_equal "200", http.get(change + "1").code
    assert_equal "409", http.get(change + "0").code
    assert_equal "503", http.get(stream).code
    assert_equal "200", http.get(change + "0").code
    assert_equal "206", http.get(stream, "Range" => "bytes=39000-").code
    [{}, {"Range" => "bytes=1000-"}].each do |headers|
      assert_raises(Errno::ECONNRESET, Errno::ECONNABORTED, EOFError) { http.get("/test-stream?interrupt=1", headers) }
    end
  ensure
    server&.shutdown
    thread&.join
  end

  def test_offline_or_shutdown_can_stop_a_paused_stream_without_closing_the_reader
    [:offline, :shutdown].each do |action|
      offline = false
      started, finished = Queue.new, Queue.new
      upstream = Net::HTTPOK.new("1.1", "200", "OK")
      upstream["Content-Length"] = (64 * 1024 * 1024).to_s
      upstream.define_singleton_method(:read_body) do |&write|
        block = "x" * 65_536
        1024.times do |i|
          started << true if i == 2
          write.call(block)
        end
      ensure
        finished << true
      end
      source = Object.new
      source.define_singleton_method(:offline?) { offline }
      source.define_singleton_method(:request) { |*, &block| block.call(upstream) }
      server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
      server.mount_proc("/") do |req, res|
        Faqieh::Stream.new(source, server:).serve(URI("https://offline.localhost/file"), req, res)
      end
      worker = Thread.new { server.start }
      reader = TCPSocket.new("127.0.0.1", server.config[:Port])
      reader.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert started.pop(timeout: 5)
      refute finished.pop(timeout: 0.4)
      if action == :offline
        offline = true
      else
        server.shutdown
      end
      assert finished.pop(timeout: 4), action
      server.shutdown
      assert worker.join(4), action
    ensure
      reader&.close
      server&.shutdown
      worker&.join(3)
    end
  end

  def test_a_pipelined_request_does_not_cancel_the_stream_or_lose_its_first_byte
    require_relative "../packaging/test_stream"
    server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    StreamFixture.mount(server, "a" * 24_000)
    server.mount_proc("/next") { |request, response| response.body = request["X-Last"] }
    thread = Thread.new { server.start }
    reader = TCPSocket.new("127.0.0.1", server.config[:Port])
    reader.write("GET /test-stream HTTP/1.1\r\nHost: localhost\r\n\r\n" \
                 "GET /next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" \
                 "#{"X-Padding: #{"a" * 3000}\r\n" * 3}X-Last: next page\r\n\r\n")
    Timeout.timeout(5) do
      assert_match(/200 OK/, reader.gets("\r\n\r\n"))
      assert_equal "a" * 24_000, reader.read(24_000)
      assert_match(/200 OK/, reader.gets("\r\n\r\n"))
      assert_equal "next page", reader.read
    end
  ensure
    reader&.close
    server&.shutdown
    thread&.join(3)
  end

  def test_pipelined_bytes_cannot_hide_a_disconnect_during_an_upstream_wait
    server = TCPServer.new("127.0.0.1", 0)
    reader = TCPSocket.new("127.0.0.1", server.local_address.ip_port)
    socket = server.accept
    stream = Faqieh::Stream.new(nil)
    request = "GET /next HTTP/1.1\r\nHost: localhost\r\n\r\n"
    reader.write("first\n" + request)
    assert_equal "first\n", socket.gets
    2.times { refute stream.send(:disconnected?, socket) }
    reader.write(request)
    refute stream.send(:disconnected?, socket)
    assert_equal request, socket.read(request.bytesize)
    reader.close
    Timeout.timeout(2) { Thread.pass until stream.send(:disconnected?, socket) }
    assert_equal request, socket.read(request.bytesize)
  ensure
    socket&.close
    reader&.close
    server&.close
  end

  def test_a_disconnect_is_visible_at_and_beyond_the_read_buffer_boundary
    [8191, 8192, 8193, 16_384, 128 * 1024, 128 * 1024 + 1, 512 * 1024].each do |size|
      server = TCPServer.new("127.0.0.1", 0)
      reader = TCPSocket.new("127.0.0.1", server.local_address.ip_port)
      socket = server.accept
      stream = Faqieh::Stream.new(nil)
      pipeline = "GET /next HTTP/1.1\r\nHost: localhost\r\n".ljust(size, "a")
      reader.write("first\n" + pipeline.byteslice(0, 8191))
      assert_equal "first\n", socket.gets
      refute stream.send(:disconnected?, socket), size
      writer = Thread.new do
        reader.write(pipeline.byteslice(8191..))
        reader.close
      end
      Timeout.timeout(3) { Thread.pass until stream.send(:disconnected?, socket) }
      writer.value
      assert_equal pipeline, socket.read(size), size
    ensure
      socket&.close
      reader&.close
      writer&.join(1)
      server&.close
    end
  end

  def test_a_partly_buffered_next_request_replays_its_headers_and_body
    server = TCPServer.new("127.0.0.1", 0)
    stream = Faqieh::Stream.new(nil)
    [6, 150_000].product([-11, -3, 0]).each do |size, offset|
      # CRLF and Ctrl-Z must survive the Windows spill file byte for byte.
      body = "a\r\n\x1a\x00\xff".b * (size / 6)
      request = "POST /next HTTP/1.1\r\nHost: localhost\r\n" \
                "#{"X-Padding: #{"a" * 3000}\r\n" * 3}Content-Length: #{size}\r\n\r\n#{body}"
      reader = TCPSocket.new("127.0.0.1", server.local_address.ip_port)
      socket = server.accept
      prefix = request.bytesize + offset
      writer = Thread.new { reader.write(request.byteslice(0, prefix)) }
      assert socket.wait_readable(2)
      Timeout.timeout(5) do
        loop do
          refute stream.send(:disconnected?, socket)
          break if socket.instance_variable_get(:@pipeline)&.size == prefix
          Thread.pass
        end
      end
      writer.value
      reader.write(request.byteslice(prefix..))
      assert socket.to_io.wait_readable(0)
      refute socket.eof?
      parsed = Faqieh::LoopbackServer::Request.new(WEBrick::Config::HTTP)
      Timeout.timeout(3) do
        parsed.parse(socket)
        assert_equal "/next", parsed.path
        assert_equal body, parsed.body
        assert_nil socket.instance_variable_get(:@pipeline)
      end
    ensure
      socket&.close
      reader&.close
      writer&.join(1)
    end
  ensure
    server&.close
  end

  def test_offline_and_shutdown_cancel_a_stalled_header_read
    [:offline, :shutdown].each do |action|
      started, done = Queue.new, Queue.new
      offline = false
      server = Struct.new(:status).new(:Running)
      source = Object.new
      source.define_singleton_method(:offline?) { offline }
      source.define_singleton_method(:request) do |*|
        started << true
        Thread.handle_interrupt(Faqieh::Catalog::Cancelled => :on_blocking) { sleep 5 }
      ensure
        done << true
      end
      request = WEBrick::HTTPRequest.new(WEBrick::Config::HTTP)
      request.parse(StringIO.new("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"))
      worker = Thread.new do
        Faqieh::Stream.new(source, server:).serve(URI("https://offline.localhost/audio"), request, nil)
      rescue Faqieh::Catalog::Failure
        :interrupted
      end
      assert started.pop(timeout: 2)
      action == :offline ? offline = true : server.status = :Shutdown
      assert done.pop(timeout: 2), action
      assert_equal :interrupted, worker.value
    ensure
      worker&.join
    end
  end

  def test_a_reader_cancelling_a_seek_releases_the_stalled_header_request
    started, done = Queue.new, Queue.new
    source = Object.new
    source.define_singleton_method(:offline?) { false }
    source.define_singleton_method(:request) do |*|
      started << true
      Thread.handle_interrupt(Faqieh::Catalog::Cancelled => :on_blocking) { sleep 5 }
    ensure
      done << true
    end
    server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    server.mount_proc("/") do |req, res|
      Faqieh::Stream.new(source, server:).serve(URI("https://offline.localhost/file"), req, res)
    end
    worker = Thread.new { server.start }
    reader = TCPSocket.new("127.0.0.1", server.config[:Port])
    reader.write("GET / HTTP/1.1\r\nHost: localhost\r\nRange: bytes=4096-\r\n\r\n")
    assert started.pop(timeout: 2)
    refute done.pop(timeout: 0.4)
    reader.close
    assert done.pop(timeout: 2)
  ensure
    reader&.close
    server&.shutdown
    worker&.join(3)
  end

  def test_a_reader_lost_before_headers_releases_the_waiting_producer
    done = Queue.new
    source = Object.new
    source.define_singleton_method(:request) do |*, &block|
      block.call(Net::HTTPOK.new("1.1", "200", "OK"))
    ensure
      done << true
    end
    request = WEBrick::HTTPRequest.new(WEBrick::Config::HTTP)
    request.parse(StringIO.new("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP.merge(Logger: WEBrick::Log.new(File::NULL)))
    response.request_http_version = request.http_version
    response.request_method = "GET"
    Faqieh::Stream.new(source).serve(URI("https://offline.localhost/audio"), request, response)
    socket = StringIO.new
    socket.define_singleton_method(:write) { |*| raise Errno::EPIPE }
    response.send_response(socket)
    assert done.pop(timeout: 2)
  end

  def test_an_incomplete_body_closes_the_connection_without_a_final_chunk
    assert_equal [false, "abc"], stream(length: 8)
    assert_equal [false, "3\r\nabc\r\n"], stream(interrupt: true)
    assert_equal [false, ""], stream(offline: true)
  end

  def test_a_complete_stream_can_reuse_the_connection
    assert_equal [true, "abc"], stream(length: 3)
    assert_equal [true, "3\r\nabc\r\n0\r\n\r\n"], stream
    assert_equal [true, ""], stream(length: 3, method: "HEAD")
  end
end
