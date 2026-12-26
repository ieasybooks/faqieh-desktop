require "socket"
require "stringio"
require "tempfile"
require "webrick"

module Faqieh
  # A seek may cancel the local HTTP request before the upstream responds.
  # Keep the client available for that check through WEBrick's request hook.
  class LoopbackServer < WEBrick::HTTPServer
    class Request < WEBrick::HTTPRequest
      def parse(socket)
        attributes[:client] = socket
        super
      end
    end

    def create_request(config) = Request.new(config)
  end

  class Stream
    def initialize(catalog, server: nil)
      @catalog, @server = catalog, server
    end

    # Pass the socket to the producer once WEBrick has sent the headers.
    # Backpressure from a paused player then stops reads without buffering.
    def serve(source, request, response)
      headers, client = Queue.new, Queue.new
      head = request.request_method == "HEAD"
      thread = Catalog.worker do
        # An uncached manifest is a network wait just like the audio headers.
        uri = source.respond_to?(:call) ? source.call : source
        next headers << :missing unless uri
        outgoing = (head ? Net::HTTP::Head : Net::HTTP::Get).new(uri)
        outgoing["Range"] = request["Range"] if request["Range"]
        @catalog.request(uri, outgoing) do |upstream|
          raise Catalog::Failure unless %w[200 206 416].include?(upstream.code)
          headers << upstream
          next if head
          # The client may disconnect before WEBrick calls the body proc.
          socket = client.pop or raise Disconnected
          remaining = upstream.content_length
          Catalog.read_body(upstream) do |chunk|
            raise Catalog::Offline if @catalog.offline?
            raise EOFError if remaining && (remaining -= chunk.bytesize).negative?
            begin
              Thread.handle_interrupt(Catalog::Cancelled => :on_blocking) { socket.write(chunk) }
            rescue IOError, SystemCallError
              raise Disconnected
            end
          end
          raise EOFError if remaining&.positive?
        end
        true
      rescue Disconnected
        :disconnected
      rescue *Catalog::TRANSPORT, Catalog::Failure, ArgumentError
        yield if block_given?
        false
      ensure
        headers.close
      end
      upstream = nil
      loop do
        upstream = headers.pop(timeout: 0.25)
        break if upstream || headers.closed?
        next unless stopping? || disconnected?(request.attributes[:client])

        # The producer may have received headers and started waiting for
        # the client between the timeout and cancellation.
        client.close
        Catalog.stop(thread)
        raise Catalog::Failure
      end
      raise WEBrick::HTTPStatus::NotFound if upstream == :missing
      raise Catalog::Failure unless upstream.is_a?(Net::HTTPResponse)
      response.status = upstream.code.to_i
      %w[Content-Type Content-Range Content-Length Accept-Ranges].each do |name|
        response[name] = upstream[name] if upstream[name]
      end
      return thread.join if head

      # WebKit needs length on full AND partial responses for seeking.
      response.chunked = !response["Content-Length"]
      # WEBrick skips the body if writing headers fails during a seek.
      response.define_singleton_method(:send_response) do |socket|
        super(socket)
      ensure
        client.close
      end
      response.body = proc do |socket|
        client << socket
        # A paused reader may fill the socket indefinitely. Interrupt only
        # blocking I/O when the user disconnects or the server is stopping.
        until thread.join(0.25)
          if stopping? || disconnected?(request.attributes[:client])
            Catalog.stop(thread)
            break
          end
        end
        result = thread.value
        raise Errno::EPIPE if result == :disconnected
        unless result
          # A clean FIN on a truncated fixed-length response can trigger
          # "ended" in WebKit. Abort this connection, or omit the last chunk.
          if socket.is_a?(BasicSocket)
            socket.setsockopt(Socket::Option.linger(true, 0))
            socket.close
          end
          raise EOFError, "Interrupted audio stream"
        end
      end
    rescue StandardError
      client&.close
      raise
    end

    Disconnected = Class.new(StandardError)

    private

    # A second request can already be queued when a seek is cancelled.
    # A peek would see only that request, and Ruby cannot push more than
    # 8 KiB back after WEBrick reads a line. Replay queued bytes for
    # WEBrick's next header (gets) and body (read) calls. Large bodies
    # spill to an anonymous file so the memory limit cannot conceal EOF.
    module PipelinedInput
      MEMORY = 128 * 1024

      def client_gone?
        # Bound the work per check even if the reader keeps writing.
        32.times do
          chunk = read_nonblock(8192, exception: false)
          return true if chunk.nil? || chunk == ""
          return false if chunk == :wait_readable
          @pipeline ||= StringIO.new(+"".b)
          if @pipeline.is_a?(StringIO) && @pipeline.size + chunk.bytesize > MEMORY
            # Windows already adds File::BINARY when creating an anonymous
            # file. Set binary mode on the returned handle to avoid passing it twice.
            buffer, @pipeline = @pipeline, Tempfile.create(anonymous: true).binmode
            @pipeline.write(buffer.read)
            @pipeline.rewind
          end
          cursor = @pipeline.pos
          @pipeline.seek(0, IO::SEEK_END)
          @pipeline.write(chunk)
          @pipeline.pos = cursor
        end
        false
      end

      def wait_readable(...) = @pipeline ? self : super
      def eof? = !@pipeline && super

      def close
        super
      ensure
        clear_pipeline
      end

      def gets(separator, limit)
        return super unless @pipeline
        prefix = @pipeline.gets(separator, limit)
        clear_pipeline if @pipeline.eof?
        return prefix if prefix.bytesize >= limit || prefix.end_with?(separator)
        prefix << super(separator, limit - prefix.bytesize).to_s
      end

      def read(size)
        return super unless @pipeline
        prefix = @pipeline.read(size)
        clear_pipeline if @pipeline.eof?
        prefix << super(size - prefix.bytesize).to_s if prefix.bytesize < size
        prefix
      end

      private

      def clear_pipeline
        @pipeline&.close
        @pipeline = nil
      end
    end

    def disconnected?(socket)
      return false unless socket && socket.wait_readable(0)
      socket.extend(PipelinedInput) unless socket.is_a?(PipelinedInput)
      socket.client_gone?
    rescue IOError, SystemCallError
      true
    end

    def stopping? = @catalog.offline? || @server&.status == :Shutdown
  end
end
