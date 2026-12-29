require "net/http"
require "openssl"
require "json"
require_relative "catalog_download"
require_relative "device"

module Faqieh
  class Catalog
    Failure = Class.new(StandardError)
    VersionChanged = Class.new(Failure)
    NotFound = Class.new(Failure)
    class Throttled < Failure
      attr_reader :retry_at

      def initialize(retry_after)
        delay = Integer(retry_after, exception: false)
        @retry_at = Time.now.to_f + (delay&.positive? ? [delay, 3600].min : 60)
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
        Net::HTTP.start(uri.host, uri.port, **Device.https, open_timeout: [4, timeout].min,
                        read_timeout: timeout, max_retries: 0) do |connection|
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
      raise NotFound if response.code == "404"
      raise Failure, "HTTP #{response.code}" unless response.code == "200"
      body = JSON.parse(response.body)
      raise Failure unless body.is_a?(Hash)
      body
    end

    def manifest(kind, id, refresh: false)
      CatalogDownload.new(self, refresh:).fetch(kind, Integer(id))
    end

    # A player can request several ranges in a single seek. Keep just the current
    # stream in memory and refresh short-lived storage links between sessions.
    def stream_source(id, version: nil)
      cached = @stream
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return cached[:uri] if cached && cached[:id] == id && (!version || cached[:version] == version) && now < cached[:expires]
      record = manifest("media", id)
      raise VersionChanged if version && version != record["audio_version"]
      audio = record.fetch("audio")
      return unless audio
      uri = URI(audio.fetch("url"))
      raise ArgumentError unless allowed?(uri)
      @stream = {id:, uri:, version: record["audio_version"], expires: now + 60}
      uri
    end

    def picture(url)
      uri = URI(url)
      body = +"".b
      request(uri, Net::HTTP::Get.new(uri)) do |response|
        raise Failure unless response.code == "200" && %w[image/jpeg image/png image/webp].include?(response.content_type)
        length = response.content_length
        Catalog.read_body(response) do |chunk|
          body << chunk
          raise Failure if body.bytesize > 4_194_304
        end
        # Net::HTTP can finish a fixed-length body early without raising.
        raise Failure if body.empty? || (length && body.bytesize != length)
        return [body, response.content_type]
      end
    end

    def segments(id, lang, version:, revision:)
      raise ArgumentError unless %w[ar en].include?(lang)
      response = json("/api/v1/media/#{Integer(id)}/transcripts/#{lang}?full=true&embed=download&fields=content,start_time,end_time")
      meta = response["meta"]
      raise VersionChanged unless version && meta.is_a?(Hash) && meta["audio_version"] == version && meta["updated_at"] == revision
      data = response.fetch("data")
      raise Failure unless data.is_a?(Hash) && data.fetch("medium_id") == id && data.fetch("language") == lang
      rows = data.fetch("segments")
      raise Failure unless rows.is_a?(Array) && rows.all?(Hash)
      rows.reject { |row| row["content"].to_s.match?(/\A[[:space:]]*\z/) }
    end
  end
end
