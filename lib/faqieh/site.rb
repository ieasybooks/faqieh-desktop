require "http/cookie"
require "http/cookie_jar"
require_relative "catalog"

module Faqieh
  # The browser talks to one loopback origin. Only this adapter talks to Rails
  # with the installation's account cookies. Public media requests never use them.
  class Site
    REQUEST = %w[Accept Accept-Language Content-Type Turbo-Frame Sec-Fetch-Site Sec-Fetch-Dest Sec-Fetch-Mode X-CSRF-Token X-Requested-With X-Faqieh-Turbo-Visit User-Agent].freeze
    RESPONSE = %w[content-type content-language content-security-policy content-disposition turbo-location].freeze

    def initialize(catalog, profile)
      @catalog, @profile = catalog, profile
      @jar = HTTP::CookieJar.new
      @lock = Mutex.new
      @generation = 0
      JSON.parse(profile.get("cookies") || "[]").each { |value| @jar.parse(value, catalog.site) }
    end

    def clear
      @lock.synchronize do
        @generation += 1
        @jar.clear
        @profile.set("cookies", "[]")
      end
    end

    def visit(request, response, path: request.unparsed_uri)
      raise ArgumentError unless path.start_with?("/") && !path.start_with?("//")
      uri = URI(@catalog.site.origin + path)
      raise ArgumentError unless uri.origin == @catalog.site.origin
      headers = REQUEST.filter_map { |key| [key, request[key]] if request[key] }.to_h
      headers["X-Faqieh-Desktop"] = "1"
      headers["Origin"] = uri.origin if request["Origin"]
      generation = @lock.synchronize do
        headers["Cookie"] = HTTP::Cookie.cookie_value(@jar.cookies(uri))
        @generation
      end
      method = { "GET" => Net::HTTP::Get, "HEAD" => Net::HTTP::Head, "POST" => Net::HTTP::Post,
                 "PATCH" => Net::HTTP::Patch, "PUT" => Net::HTTP::Put, "DELETE" => Net::HTTP::Delete }.fetch(request.request_method)
      outgoing = method.new(uri, headers)
      outgoing.body = request.body if outgoing.request_body_permitted?
      upstream = @catalog.request(uri, outgoing)
      @lock.synchronize do
        raise Catalog::Offline unless generation == @generation
        if (values = upstream.get_fields("Set-Cookie"))
          values.each { |value| @jar.parse(value, uri) }
          saved = @jar.each.reject(&:session?).map(&:set_cookie_value)
          @profile.set("cookies", JSON.generate(saved))
        end
      end
      response.status = upstream.code.to_i
      RESPONSE.each { |key| response[key] = upstream[key] if upstream[key] }
      if upstream["Location"]
        location = uri + upstream["Location"]
        raise Catalog::Failure unless location.origin == uri.origin
        response["Location"] = location.request_uri
      end
      response.body = upstream.body || ""
    end
  end
end
