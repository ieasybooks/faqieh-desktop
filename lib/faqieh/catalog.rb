require "net/http"
require "openssl"
require "json"

module Faqieh
  class Catalog
    Failure = Class.new(StandardError)
    class Throttled < Failure
      attr_reader :retry_at

      def initialize(retry_after)
        delay = Integer(retry_after, exception: false)
        @retry_at = Time.now.to_f + (delay&.positive? ? delay : 60)
        super("HTTP 429")
      end
    end
    Offline = Class.new(IOError)
    TRANSPORT = [SocketError, Timeout::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse].freeze
    attr_reader :site

    # Only deliver cancellation inside a network wait. A switch or unplug must
    # never interrupt a database transaction or a rename of a verified file.
    Cancelled = Class.new(StandardError)

    def self.worker(&work)
      ready = Queue.new
      worker = Thread.new do
        Thread.handle_interrupt(Cancelled => :never) do
          ready << true
          work.call
        end
      rescue Cancelled
        nil
      end
      ready.pop
      worker
    end

    def self.stop(worker)
      return unless worker
      worker.raise(Cancelled) if worker.alive?
      worker.join
    end

    def self.read_body(response)
      Thread.handle_interrupt(Cancelled => :on_blocking) do
        response.read_body do |chunk|
          Thread.handle_interrupt(Cancelled => :never) { yield chunk }
        end
      end
    end

    def initialize(site, offline:)
      @site = URI(site)
      raise ArgumentError, "HTTPS site required" unless @site.is_a?(URI::HTTPS) && !@site.userinfo && @site.path.empty?
      @offline = offline
    end

    def offline? = @offline.call

    def request(uri, request, timeout: 20, &block)
      raise Offline if @offline.call
      raise ArgumentError unless allowed?(uri)
      request["Accept-Encoding"] = "identity" if block
      Thread.handle_interrupt(Cancelled => :on_blocking) do
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: [4, timeout].min,
                        read_timeout: timeout, max_retries: 0, verify_mode: OpenSSL::SSL::VERIFY_PEER) do |connection|
          raise Offline if @offline.call
          return connection.request(request) unless block
          connection.request(request) do |response|
            Thread.handle_interrupt(Cancelled => :never) { block.call(response) }
          end
        end
      end
    end

    def allowed?(uri)
      uri.is_a?(URI::HTTPS) && !uri.userinfo && [site.origin, "https://files.faqieh.com"].include?(uri.origin)
    end

    def reachable?
      uri = site + "/up"
      request(uri, Net::HTTP::Head.new(uri), timeout: 3).code == "200"
    rescue *TRANSPORT
      false
    end

    def json(path)
      uri = site + path
      response = request(uri, Net::HTTP::Get.new(uri, "Accept" => "application/json"))
      raise Throttled.new(response["Retry-After"]) if response.code == "429"
      raise Failure, "HTTP #{response.code}" unless response.code == "200"
      JSON.parse(response.body)
    end

    def manifest(kind, id, refresh: false)
      collection = { "media" => "media", "playlist" => "playlists" }.fetch(kind)
      path = "/desktop/v1/#{collection}/#{Integer(id)}"
      result = json(refresh ? "#{path}?refresh=1" : path)
      raise Failure unless result.fetch("id") == Integer(id)
      result
    end

    # A player can request several ranges in a single seek. Keep just the current
    # stream in memory and refresh short-lived storage links between sessions.
    def stream_source(id)
      cached = @stream
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return cached[:uri] if cached && cached[:id] == id && now < cached[:expires]
      audio = manifest("media", id).fetch("audio")
      return unless audio
      uri = URI(audio.fetch("url"))
      raise ArgumentError unless allowed?(uri)
      @stream = {id:, uri:, expires: now + 60}
      uri
    end

    def picture(url)
      uri = URI(url)
      body = +"".b
      request(uri, Net::HTTP::Get.new(uri)) do |response|
        raise Failure unless response.code == "200" && %w[image/jpeg image/png image/webp].include?(response.content_type)
        Catalog.read_body(response) do |chunk|
          body << chunk
          raise Failure if body.bytesize > 4_194_304
        end
        raise Failure if body.empty?
        return [body, response.content_type]
      end
    end

    def segments(id, lang)
      raise ArgumentError unless %w[ar en].include?(lang)
      data = json("/api/v1/media/#{Integer(id)}/transcripts/#{lang}?full=true&fields=content,start_time,end_time").fetch("data")
      raise Failure unless data.fetch("medium_id") == id && data.fetch("language") == lang
      data.fetch("segments")
    end
  end
end
