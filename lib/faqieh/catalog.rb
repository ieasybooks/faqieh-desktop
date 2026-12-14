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

    def initialize(site, offline:)
      @site = URI(site)
      raise ArgumentError, "HTTPS site required" unless @site.is_a?(URI::HTTPS) && !@site.userinfo && @site.path.empty?
      @offline = offline
    end

    def offline? = @offline.call

    def request(uri, request, timeout: 20, &block)
      raise Offline if @offline.call
      raise ArgumentError unless allowed?(uri)
      request["Accept-Encoding"] = "identity"
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: [4, timeout].min,
                      read_timeout: timeout, max_retries: 0, verify_mode: OpenSSL::SSL::VERIFY_PEER) do |connection|
        raise Offline if @offline.call
        connection.request(request, &block)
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

    def manifest(kind, id)
      collection = { "media" => "media", "playlist" => "playlists" }.fetch(kind)
      result = json("/desktop/v1/#{collection}/#{Integer(id)}")
      raise Failure unless result.fetch("id") == Integer(id)
      result
    end

    def picture(url)
      uri = URI(url)
      body = +"".b
      request(uri, Net::HTTP::Get.new(uri)) do |response|
        raise Failure unless response.code == "200" && %w[image/jpeg image/png image/webp].include?(response.content_type)
        response.read_body do |chunk|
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
