module Faqieh
  class Stream
    def initialize(catalog)
      @catalog = catalog
    end

    # A bounded pipe hands ranges to the player without buffering a whole recording in RAM.
    def serve(uri, request, response)
      reader, writer = IO.pipe
      headers = Queue.new
      thread = Thread.new do
        command = request.request_method == "HEAD" ? Net::HTTP::Head : Net::HTTP::Get
        outgoing = command.new(uri)
        outgoing["Range"] = request["Range"] if request["Range"]
        @catalog.request(uri, outgoing) do |upstream|
          raise Catalog::Failure unless %w[200 206 416].include?(upstream.code)
          headers << upstream
          if command == Net::HTTP::Get
            upstream.read_body do |chunk|
              break if @catalog.offline?
              writer.write(chunk)
            end
          end
        end
      rescue *Catalog::TRANSPORT, Catalog::Failure, ArgumentError => error
        headers << error
      ensure
        writer.close
        headers.close
      end
      upstream = headers.pop
      raise Catalog::Failure unless upstream.is_a?(Net::HTTPResponse)
      response.status = upstream.code.to_i
      %w[Content-Type Content-Range Content-Length Accept-Ranges].each do |name|
        response[name] = upstream[name] if upstream[name]
      end
      if request.request_method == "HEAD"
        reader.close
        thread.join
      else
        response.chunked = true unless response["Content-Length"]
        response.body = proc do |socket|
          begin
            IO.copy_stream(reader, socket)
          ensure
            reader.close
          end
        end
      end
    rescue StandardError
      reader&.close
      raise
    end
  end
end
