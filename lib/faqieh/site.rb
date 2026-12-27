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

    def initialize(catalog, profile, &on_change)
      @catalog, @profile = catalog, profile
      @on_change = on_change
      @account = profile.get("account") || "guest"
      @jar = HTTP::CookieJar.new
      @lock = Mutex.new
      @generation = 0
      @account_version = 0
      JSON.parse(profile.get("cookies") || "[]").each { |value| @jar.parse(value, catalog.site) }
    end

    attr_reader :account_version

    def with_account
      @lock.synchronize { yield @account_version }
    end

    def signed_in? = @account != "guest"

    def clear(expected: nil)
      @lock.synchronize do
        # A replacement document can finish an interrupted sign-out. Never
        # clear a newer account or invalidate a guest document a second time.
        return false if expected && (!signed_in? || expected.to_s != @account_version.to_s)
        previous = @generation
        @generation += 1
        @jar.clear
        @profile.transaction do
          @profile.set("cookies", "[]")
          account("guest")
        end
        @sign_out = [previous, @generation]
        true
      end
    end

    def visit(request, response, path: request.unparsed_uri, body: nil, method: request.request_method, guest_generation: nil)
      raise ArgumentError unless path.start_with?("/") && !path.start_with?("//")
      uri = URI(@catalog.site.origin + public_path(path))
      raise ArgumentError unless uri.origin == @catalog.site.origin
      headers = REQUEST.filter_map { |key| [key, request[key]] if request[key] }.to_h
      headers["X-Faqieh-Desktop"] = VERSION
      headers["Origin"] = uri.origin if request["Origin"]
      asset = method == "GET" && uri.path.start_with?("/assets/")
      if asset
        %w[If-None-Match If-Modified-Since].each { |name| headers[name] = request[name] if request[name] }
      end
      generation = @lock.synchronize do
        raise Superseded if guest_generation && guest_generation != @generation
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
    rescue Superseded
      # Back can reach the proxy just before the sign-out sent on unload.
      # Discard that response and its cookies. Only a top-level read can
      # try again, once, in the guest session created by this sign-out.
      raise if guest_generation || method != "GET" || prefetch || request["Turbo-Frame"]
      raise unless request["Sec-Fetch-Dest"] == "document"
      guest_generation = @lock.synchronize { @generation if @sign_out == [generation, @generation] }
      raise unless guest_generation
      visit(request, response, path:, method:, guest_generation:)
    end

    private

    # A reconnect can forward a pending selection directly or inside a
    # sign-in return address. Keep it local even for a cached link.
    def public_path(path)
      address, hash, fragment = path.partition("#")
      base, _, query = address.partition("?")
      return path if query.empty?
      pairs = query.split("&", -1)
      public_pairs = pairs.filter_map do |pair|
        key, _, value = pair.partition("=")
        case CGI.unescape(key)
        when "desktop_recording" then next
        when "return_to"
          destination = CGI.unescape(value)
          filtered = public_path(destination)
          next "#{key}=#{CGI.escape(filtered)}" if filtered != destination
        end
        pair
      end
      return path if public_pairs == pairs
      search = public_pairs.empty? ? "" : "?#{public_pairs.join("&")}"
      base + search + hash + fragment
    end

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
      @profile.set("account", value)
      @on_change&.call
    end
  end
end
