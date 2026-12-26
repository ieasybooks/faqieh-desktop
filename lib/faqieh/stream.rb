require "socket"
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

    def disconnected?(socket)
      return false unless socket && socket.wait_readable(0)
      # WEBrick has already called gets. Ruby can put back at most one
      # 8 KiB read buffer after that. Leave longer pipelines on the socket
      # and peek for EOF at the boundary without consuming another byte.
      buffered = +"".b
      while buffered.bytesize < 8192
        chunk = socket.read_nonblock(8192 - buffered.bytesize, exception: false)
        return true if chunk.nil?
        return false if chunk == :wait_readable
        buffered << chunk
      end
      socket.recv_nonblock(1, Socket::MSG_PEEK, exception: false) == ""
    rescue IOError, SystemCallError
      true
    ensure
      socket.ungetbyte(buffered) if buffered && !buffered.empty?
    end

    def stopping? = @catalog.offline? || @server&.status == :Shutdown
  end
end
