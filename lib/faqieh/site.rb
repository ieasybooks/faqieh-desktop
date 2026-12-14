require "http/cookie"
require "http/cookie_jar"
require_relative "catalog"

module Faqieh
  # The browser talks to one loopback origin. Only this adapter talks to Rails
  # with the installation's account cookies. Public media requests never use them.
  class Site
    Superseded = Class.new(StandardError)
    REQUEST = %w[Accept Accept-Language Content-Type Turbo-Frame Sec-Fetch-Site Sec-Fetch-Dest Sec-Fetch-Mode X-CSRF-Token X-Requested-With X-Faqieh-Turbo-Visit User-Agent].freeze
    RESPONSE = %w[content-type content-language content-security-policy content-disposition turbo-location].freeze

    def initialize(catalog, profile, &on_change)
      @catalog, @profile = catalog, profile
      @on_change = on_change
      @account = profile.get("account") || "guest"
      @jar = HTTP::CookieJar.new
      @lock = Mutex.new
      @generation = 0
      JSON.parse(profile.get("cookies") || "[]").each { |value| @jar.parse(value, catalog.site) }
    end

    attr_reader :generation

    def signed_in? = @account != "guest"

    def clear
      @lock.synchronize do
        @generation += 1
        @jar.clear
        @profile.transaction do
          @profile.set("cookies", "[]")
          account("guest")
        end
      end
    end

    def visit(request, response, path: request.unparsed_uri, body: nil)
      raise ArgumentError unless path.start_with?("/") && !path.start_with?("//")
      uri = URI(@catalog.site.origin + path)
      raise ArgumentError unless uri.origin == @catalog.site.origin
      headers = REQUEST.filter_map { |key| [key, request[key]] if request[key] }.to_h
      headers["X-Faqieh-Desktop"] = "1"
      headers["Origin"] = uri.origin if request["Origin"]
      asset = request.request_method == "GET" && uri.path.start_with?("/assets/")
      generation = @lock.synchronize do
        headers["Cookie"] = HTTP::Cookie.cookie_value(@jar.cookies(uri)) unless asset
        @generation
      end
      method = { "GET" => Net::HTTP::Get, "HEAD" => Net::HTTP::Head, "POST" => Net::HTTP::Post,
                 "PATCH" => Net::HTTP::Patch, "PUT" => Net::HTTP::Put, "DELETE" => Net::HTTP::Delete }.fetch(request.request_method)
      outgoing = method.new(uri, headers)
      outgoing.body = body || request.body if outgoing.request_body_permitted?
      upstream = @catalog.request(uri, outgoing)
      accept_response(generation, uri, upstream) unless asset
      response.status = upstream.code.to_i
      RESPONSE.each { |key| response[key] = upstream[key] if upstream[key] }
      if upstream["Location"]
        location = uri + upstream["Location"]
        raise Catalog::Failure unless location.origin == uri.origin
        response["Location"] = location.request_uri
      end
      response.body = upstream.body || ""
    end

    private

    def accept_response(generation, uri, upstream)
      @lock.synchronize do
        raise Superseded unless generation == @generation
        raise Catalog::Offline if @catalog.offline?
        # Late frame responses from the previous page must not replace a sign-in return location.
        @generation += 1 if uri.path.end_with?("/users/sign_in", "/users/sign_up")
        account(upstream["X-Faqieh-Account"]) if upstream["X-Faqieh-Account"]
        if (values = upstream.get_fields("Set-Cookie"))
          values.each { |value| @jar.parse(value, uri) }
          saved = @jar.each.reject(&:session?).map(&:set_cookie_value)
          @profile.set("cookies", JSON.generate(saved))
        end
      end
    end

    def account(value)
      return if @account == value
      @generation += 1
      @account = value
      @profile.set("account", value)
      @on_change&.call
    end
  end
end
