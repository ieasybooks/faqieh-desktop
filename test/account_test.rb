require_relative "test_helper"

class AccountTest < DesktopTest
  def test_a_second_window_cannot_keep_an_old_session_alive
    @profile.set("cookies", "[]")
    assert_raises(Faqieh::Profile::InUse) { Faqieh::Profile.new(@dir) }
    @profile.close
    @profile = Faqieh::Profile.new(@dir)
    assert_equal "[]", @profile.get("cookies")
  end

  def test_browser_exchange_is_bound_to_the_current_attempt_and_can_only_finish_once
    login = Faqieh::BrowserLogin.new("https://faqieh.com", 41322)
    assert_raises(ArgumentError) { login.start("unknown", "ar") }
    first = URI(login.start("apple", "ar").first)
    old = URI.decode_www_form(first.query).to_h.fetch("state")
    login.cancel
    refute login.receive("state" => old)
    url, attempt = login.start("google", "en")
    params = URI.decode_www_form(URI(url).query).to_h
    assert_equal "41322", params["port"]
    assert_equal "desktop", params["platform"]
    login.cancel(old)
    assert_equal :waiting, login.status(attempt)
    refute login.receive("state" => old)
    code = SecureRandom.urlsafe_base64(32)
    assert login.receive("state" => params["state"], "code" => code)
    refute login.receive("state" => params["state"], "code" => code)
    assert_equal :ready, login.status(attempt)
    assert_nil login.take(old)
    path, grant = login.take(attempt)
    assert_equal "/en/native/oauth/google", path
    assert_equal code, grant[:code]
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(grant[:code_verifier]), padding: false)
    assert_equal params["code_challenge"], challenge
    assert_nil login.take(attempt)
  end

  def test_discarding_the_app_session_also_discards_delayed_responses
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    changed = 0
    site = Faqieh::Site.new(catalog, @profile) { changed += 1 }
    request = Struct.new(:request_method, :unparsed_uri) { def [](key) = nil }.new("GET", "/ar")
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
    upstream = Net::HTTPOK.new("1.1", "200", "OK")
    upstream["X-Faqieh-Account"] = "12"
    upstream["Set-Cookie"] = "remember=demo; Max-Age=3600; HttpOnly; Path=/; Secure"
    def upstream.body = ""
    catalog.define_singleton_method(:request) { |*| upstream }
    site.visit(request, response)
    assert site.signed_in?
    assert_equal site.account_version.to_s, response["X-Faqieh-Account-Version"]
    assert_nil response["X-Faqieh-Account"]
    assert_includes @profile.get("cookies"), "remember"
    catalog.define_singleton_method(:request) do |*|
      site.clear
      upstream
    end
    assert_raises(Faqieh::Site::Superseded) { site.visit(request, response) }
    assert_equal 2, changed
    refute Faqieh::Site.new(catalog, @profile).signed_in?
    assert_equal "[]", @profile.get("cookies")
    assert_nil @library.get("cookies")
  end

  def test_back_overtaken_by_sign_out_only_displays_the_fresh_guest_document
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    @profile.set("account", "12")
    @profile.set("cookies", JSON.generate(["remember=demo; Max-Age=3600; Path=/; Secure"]))
    site = Faqieh::Site.new(catalog, @profile)
    requests = []
    catalog.define_singleton_method(:request) do |uri, outgoing|
      requests << [uri.request_uri, outgoing["Cookie"]]
      upstream = Net::HTTPOK.new("1.1", "200", "OK")
      if requests.one?
        version = site.account_version.to_s
        raise unless site.clear(expected: version)
        raise if site.clear(expected: version)
        upstream["X-Faqieh-Account"] = "12"
        upstream["Set-Cookie"] = "remember=late; Max-Age=3600; Path=/; Secure"
        def upstream.body = "Signed-in page"
      else
        upstream["X-Faqieh-Account"] = "guest"
        def upstream.body = "Guest page"
      end
      upstream
    end
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
    request = Net::HTTP::Get.new("/en/terms?language=en", "Sec-Fetch-Dest" => "document")
    site.visit(request, response, path: request.path, method: "GET")
    assert_equal [[request.path, "remember=demo"], [request.path, ""]], requests
    assert_equal "Guest page", response.body
    assert_equal site.account_version.to_s, response["X-Faqieh-Account-Version"]
    assert_equal "[]", @profile.get("cookies")
    refute site.signed_in?
  end

  def test_an_interrupted_sign_out_cannot_clear_a_later_account
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    @profile.set("account", "12")
    site = Faqieh::Site.new(catalog, @profile)
    version = site.account_version.to_s
    upstream = Net::HTTPOK.new("1.1", "200", "OK")
    upstream["X-Faqieh-Account"] = "34"
    def upstream.body = ""
    catalog.define_singleton_method(:request) { |*| upstream }
    request = Net::HTTP::Get.new("/en/terms")
    site.visit(request, WEBrick::HTTPResponse.new(WEBrick::Config::HTTP), path: request.path, method: "GET")
    refute site.clear(expected: version)
    assert site.signed_in?
    assert_equal "34", @profile.get("account")
  end

  def test_sign_out_never_replays_a_write_frame_prefetch_or_second_superseded_response
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    site = Faqieh::Site.new(catalog, @profile)
    count = 0
    catalog.define_singleton_method(:request) do |*|
      count += 1
      site.clear
      Net::HTTPOK.new("1.1", "200", "OK")
    end
    document = {"Sec-Fetch-Dest" => "document"}
    [
      [Net::HTTP::Post, document, 1],
      [Net::HTTP::Get, {"Sec-Fetch-Dest" => "iframe"}, 1],
      [Net::HTTP::Get, document.merge("Turbo-Frame" => "notes-list"), 1],
      [Net::HTTP::Get, document.merge("Sec-Purpose" => "prefetch"), 1],
      [Net::HTTP::Get, document, 2]
    ].each do |klass, headers, expected|
      count = 0
      request = klass.new("/en/terms", headers)
      response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
      assert_raises(Faqieh::Site::Superseded) { site.visit(request, response, path: request.path, method: request.method) }
      assert_equal expected, count
    end
  end

  def test_loading_a_sign_in_form_is_not_an_account_change
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    site = Faqieh::Site.new(catalog, @profile)
    form = Net::HTTPOK.new("1.1", "200", "OK")
    form["X-Faqieh-Account"] = "guest"
    def form.body = ""
    catalog.define_singleton_method(:request) { |*| form }
    request = Net::HTTP::Get.new("/ar/users/sign_in")
    before = site.account_version
    2.times do
      response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
      site.visit(request, response, path: request.path, method: "GET")
      assert_equal before.to_s, response["X-Faqieh-Account-Version"]
    end
    refute site.signed_in?
  end

  def test_redirect_from_an_auth_page_does_not_cancel_the_sign_in_destination
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    site = Faqieh::Site.new(catalog, @profile)
    visit = lambda do |path, headers = {}|
      response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
      site.visit(Net::HTTP::Get.new(path, headers), response, path:, method: "GET")
      response
    end
    page = Net::HTTPOK.new("1.1", "200", "OK")
    page["X-Faqieh-Account"] = "12"
    def page.body = "Home"
    redirect = Net::HTTPFound.new("1.1", "302", "Found")
    redirect["Location"] = "/en"
    def redirect.body = ""
    auth_response = redirect
    prefetch = nil
    catalog.define_singleton_method(:request) do |uri, _|
      case uri.path
      when "/en"
        # A status poll refreshes the old document while Home is loading.
        prefetch ? visit.call("/en/users/sign_up", prefetch) : visit.call("/en/users/sign_in")
        page
      when "/en/users/sign_in" then auth_response
      else page
      end
    end
    visit.call("/desktop/v1/session")
    assert_equal "Home", visit.call("/en").body

    [{ "X-Sec-Purpose" => "prefetch" }, { "Sec-Purpose" => "prefetch;prerender" }].each do |headers|
      prefetch = headers
      assert_equal "Home", visit.call("/en").body
    end
    prefetch = nil

    # An actual form must still protect its return path from older responses.
    auth_response = page
    assert_raises(Faqieh::Site::Superseded) { visit.call("/en") }
  end

  def test_a_web_deployment_must_accept_the_desktop_protocol_before_display
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    site = Faqieh::Site.new(catalog, @profile)
    request = Struct.new(:request_method, :unparsed_uri) { def [](key) = nil }.new("GET", "/ar")
    response = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
    page = Net::HTTPOK.new("1.1", "200", "OK")
    page["content-type"] = "text/html; charset=utf-8"
    def page.body = "<!doctype html><title>Faqieh</title>"
    catalog.define_singleton_method(:request) { |*| page }
    assert_raises(Faqieh::Site::Incompatible) { site.visit(request, response) }
    page["X-Faqieh-Desktop"] = "2"
    assert_raises(Faqieh::Site::Incompatible) { site.visit(request, response) }
    page["X-Faqieh-Desktop"] = "1"
    site.visit(request, response)
    assert_equal page.body, response.body
  end

  def test_support_mail_only_allows_the_site_address_without_headers
    assert Faqieh::Browser.allowed?(URI("mailto:easybooksdev@gmail.com"))
    refute Faqieh::Browser.allowed?(URI("mailto:easybooksdev@gmail.com?bcc=other@example.test"))
    refute Faqieh::Browser.allowed?(URI("mailto:other@example.test"))
  end

  def test_email_sharing_opens_only_an_unaddressed_draft
    assert Faqieh::Browser.allowed?(URI("mailto:?subject=Lesson&body=Lesson%0A%0Ahttps%3A%2F%2Fexample.test"))
    %w[mailto:person@example.test?subject=Test&body=Hi mailto:?subject=Hello&bcc=other@example.test&body=Text
       mailto:?subject=Hello%0D%0Abcc%3Aother&body=Text].each do |address|
      refute Faqieh::Browser.allowed?(URI(address))
    end
  end

  def test_external_links_reject_unsafe_addresses
    %w[file:///tmp/secret javascript:confirmation https://person@example.com].each do |url|
      assert_raises(ArgumentError) { Faqieh::Browser.open(url) }
    end
  end
end
