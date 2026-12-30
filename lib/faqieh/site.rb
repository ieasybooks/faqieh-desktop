require "cgi/escape"
require "http/cookie"
require "http/cookie_jar"
require_relative "catalog"

module Faqieh
  # The browser talks to one loopback origin. Only this adapter talks to Rails
  # with the installation's account cookies. Public media requests never use them.
  class Site
    VERSION = "1"
    Superseded = Class.new(StandardError)
    Incompatible = Class.new(StandardError)
    REQUEST = %w[Accept Accept-Language Content-Type Turbo-Frame Sec-Fetch-Site Sec-Fetch-Dest Sec-Fetch-Mode X-CSRF-Token X-Requested-With X-Faqieh-Turbo-Visit User-Agent].freeze
    RESPONSE = %w[content-type content-language content-security-policy content-disposition turbo-location x-faqieh-audio-version].freeze

    def initialize(catalog, profile)
      @catalog, @profile = catalog, profile
      @account = profile.get("account") || "guest"
      @jar = HTTP::CookieJar.new
      @lock = Mutex.new
      @generation = 0
      @account_version = 0
      @chrome = {}
      JSON.parse(profile.get("cookies") || "[]").each { |value| @jar.parse(value, catalog.site) }
    end

    attr_reader :account_version

    def with_account
      @lock.synchronize { yield @account_version }
    end

    def signed_in? = @account != "guest"

    def chrome(lang)
      @lock.synchronize { [@account_version, signed_in?, @chrome[lang]&.dup] }
    end

    def cache_chrome(lang, version, fragments)
      @lock.synchronize do
        return unless version == @account_version && signed_in?
        slot = (@chrome[lang] ||= {})
        fragments.each { |key, value| slot[key] = value unless value.nil? }
      end
    end

    def clear
      @lock.synchronize do
        @generation += 1
        @jar.clear
        @profile.transaction do
          @profile.set("cookies", "[]")
          account("guest")
        end
        true
      end
    end

    def visit(request, response, path: request.unparsed_uri, body: nil, method: request.request_method)
      raise ArgumentError unless path.start_with?("/") && !path.start_with?("//")
      uri = URI(@catalog.site.origin + path)
      raise ArgumentError unless uri.origin == @catalog.site.origin
      headers = REQUEST.filter_map { |key| [key, request[key]] if request[key] }.to_h
      headers["X-Faqieh-Desktop"] = VERSION
      headers["Origin"] = uri.origin if request["Origin"]
      asset = method == "GET" && uri.path.start_with?("/assets/")
      if asset
        %w[If-None-Match If-Modified-Since].each { |name| headers[name] = request[name] if request[name] }
      end
      generation = @lock.synchronize do
        headers["Cookie"] = HTTP::Cookie.cookie_value(@jar.cookies(uri)) unless asset
        @generation
      end
      message = { "GET" => Net::HTTP::Get, "HEAD" => Net::HTTP::Head, "POST" => Net::HTTP::Post,
                 "PATCH" => Net::HTTP::Patch, "PUT" => Net::HTTP::Put, "DELETE" => Net::HTTP::Delete }.fetch(method)
      outgoing = message.new(uri, headers)
      outgoing.body = body || request.body if outgoing.request_body_permitted?
      upstream = @catalog.request(uri, outgoing)
      if upstream.code == "200" && upstream.content_type == "text/html" && upstream["X-Faqieh-Desktop"] != VERSION &&
         (request["Sec-Fetch-Dest"] == "document" || uri.path.match?(%r{\A/(ar|en)\z}) || upstream.body.to_s.match?(/\A\s*<!doctype html/i))
        raise Incompatible
      end
      unless asset
        prefetch = request["X-Sec-Purpose"] == "prefetch" || request["Sec-Purpose"].to_s.start_with?("prefetch")
        response["X-Faqieh-Account-Version"] = accept_response(generation, uri, upstream, prefetch:).to_s
      end
      response.status = upstream.code.to_i
      if asset && %w[200 304].include?(upstream.code)
        %w[cache-control etag last-modified].each { |key| response[key] = upstream[key] if upstream[key] }
      end
      RESPONSE.each { |key| response[key] = upstream[key] if upstream[key] }
      if upstream["Location"]
        location = uri + upstream["Location"]
        raise Catalog::Failure unless location.origin == uri.origin
        # The browser needs the passage after sign-in, even though fragments
        # are never part of an HTTP request target.
        response["Location"] = location.request_uri + (location.fragment ? "##{location.fragment}" : "")
      end
      response.body = upstream.body || ""
    end

    private

    def accept_response(generation, uri, upstream, prefetch:)
      @lock.synchronize do
        raise Superseded unless generation == @generation
        raise Catalog::Offline if @catalog.offline?
        # Protect a new form's return location from late frame responses.
        # A poll of the old form can redirect while the signed-in page loads.
        @generation += 1 if !prefetch && upstream.code == "200" && uri.path.end_with?("/users/sign_in", "/users/sign_up")
        account(upstream["X-Faqieh-Account"]) if upstream["X-Faqieh-Account"]
        if (values = upstream.get_fields("Set-Cookie"))
          values.each { |value| @jar.parse(value, uri) }
          saved = @jar.each.reject(&:session?).map(&:set_cookie_value)
          @profile.set("cookies", JSON.generate(saved))
        end
        @account_version
      end
    end

    def account(value)
      return if @account == value
      @generation += 1
      @account_version += 1
      @account = value
      @chrome.clear
      @profile.set("account", value)
    end
  end
end
