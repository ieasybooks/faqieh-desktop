# Only mounted in the disposable WebView2 test. Hold the redirect destination
# until a concurrent refresh of the previous form has gone through Site.
module SignInFixture
  def self.mount(server, profile)
    loading, refreshed = Queue.new, Queue.new
    catalog = Faqieh::Catalog.new("https://example.test", offline: -> { false })
    site = Faqieh::Site.new(catalog, profile)
    catalog.define_singleton_method(:request) do |uri, request|
      if uri.path == "/test-account/home"
        loading << true
        raise "Missing form refresh" unless refreshed.pop(timeout: 4)
        response = Net::HTTPOK.new("1.1", "200", "OK")
        response["Content-Type"] = "text/html"
        response["X-Faqieh-Desktop"] = Faqieh::Site::VERSION
        def response.body = "<p>Home</p>"
      else
        response = request.method == "POST" ? Net::HTTPSeeOther.new("1.1", "303", "See Other") :
          Net::HTTPFound.new("1.1", "302", "Found")
        response["Location"] = "/test-account/home"
        def response.body = ""
      end
      response["X-Faqieh-Account"] = "12"
      response
    end
    server.mount_proc("/test-account") do |req, res|
      poll = req.request_method == "GET" && req.path.end_with?("/users/sign_in")
      raise "Missing sign-in navigation" if poll && !loading.pop(timeout: 4)
      site.visit(req, res)
      refreshed << true if poll
    rescue Faqieh::Site::Superseded
      res.status = 204
    end
  end
end
