require_relative "test_helper"

class AccountTest < DesktopTest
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

  def test_external_links_must_be_web_addresses
    %w[file:///tmp/secret javascript:confirmation https://person@example.com].each do |url|
      assert_raises(ArgumentError) { Faqieh::Browser.open(url) }
    end
  end
end
