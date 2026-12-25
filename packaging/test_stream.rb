# Served only in the disposable WebKitGTK window. Exercise the actual stream
# proxy, including slow 200 responses, range reads, and a broken connection.
module StreamFixture
  # WebKitGTK can buffer the whole short sample before reporting playback.
  # Remux a longer, seekable WebM in the disposable profile so the test
  # interrupts an active transfer and seeks beyond the current buffer.
  def self.recording(directory)
    path = File.join(directory, "stream.webm")
    system(Faqieh::Device::HOST_ENV, "ffmpeg", "-nostdin", "-v", "error", "-stream_loop", "8",
           "-i", File.join(__dir__, "sample.webm"), "-map", "0:a", "-c", "copy", path, exception: true)
    File.binread(path)
  end

  def self.mount(server, audio)
    cut, interrupted_body = Queue.new, Queue.new
    server.mount_proc("/test-stream-cut") do |_, response|
      cut << true
      response.status = 409 unless interrupted_body.pop(timeout: 4)
      response.body = ""
    end
    unavailable = false
    server.mount_proc("/test-stream-availability") do |request, response|
      unavailable = request.query["offline"] == "1"
      response.body = ""
    end
    serve = proc do |request, response|
      interrupted = request.query["interrupt"]
      if request.path.start_with?("/_desktop/") && (unavailable || request.query.sort != [["source", "stream"], ["v", "test-version"]])
        response["Cache-Control"] = "no-store"
        response.status = 503
        response.body = ""
        next
      end
      source = Object.new
      source.define_singleton_method(:offline?) { false }
      source.define_singleton_method(:request) do |_, command, &receive|
        range = command["Range"]&.match(/\Abytes=(\d+)-(\d*)\z/)
        from = range ? range[1].to_i : 0
        last = range && !range[2].empty? ? [range[2].to_i, audio.size - 1].min : audio.size - 1
        body = audio.byteslice(from..last)
        upstream = range ? Net::HTTPPartialContent.new("1.1", "206", "Partial Content") : Net::HTTPOK.new("1.1", "200", "OK")
        upstream["Content-Type"] = "audio/webm"
        upstream["Accept-Ranges"] = "bytes"
        upstream["Content-Length"] = body.size.to_s
        upstream["Content-Range"] = "bytes #{from}-#{last}/#{audio.size}" if range
        upstream.define_singleton_method(:read_body) do |&read|
          0.step(body.size - 1, 4096) do |offset|
            raise EOFError if interrupted == "1" && offset >= 32768
            if interrupted == "armed" && cut.pop(timeout: 0)
              interrupted_body << true
              raise EOFError
            end
            read.call(body.byteslice(offset, 4096))
            sleep 0.12
          end
        end
        receive.call(upstream)
      end
      Faqieh::Stream.new(source, server:).serve(URI("https://offline.localhost/audio"), request, response)
    end
    server.mount_proc("/test-stream", &serve)
    server.mount_proc("/_desktop/audio/99001", &serve)
  end
end
