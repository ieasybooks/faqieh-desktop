require_relative "test_helper"

class WindowTest < DesktopTest
  def setup
    super
    save
    @library.close
    @profile.set("offline", "1")
    @server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    @port = @server.config[:Port]
    @app = Faqieh::App.new(@server, @profile, site: "https://faqieh.com")
    @server.mount "/", Faqieh::App, @app
    @app.start
    @thread = Thread.new { @server.start }
    @origin = "http://127.0.0.1:#{@port}"
    path = File.join(@dir, "tmp", "launch-#{@port}.html")
    @form = {"launch" => File.read(path)[/name="launch" value="(\w+)"/, 1]}
    @launch = URI("#{@origin}/_desktop/launch")
    response = Net::HTTP.post_form(@launch, @form)
    @cookie = response.fetch("Set-Cookie").split(";").first
  end

  def teardown
    @server.shutdown
    @thread.join
    @app.stop
    super
  end

  def get(path, headers = {})
    Net::HTTP.get_response(URI("#{@origin}/_desktop/#{path}"), headers)
  end

  def test_manual_mode_only_serves_local_files_and_keeps_the_current_media
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    page = Net::HTTP.get_response(URI("#{@origin}/ar/media/268454"), headers)
    assert_includes page.body, 'data-study="268454"'
    assert_includes page.body.force_encoding("UTF-8"), "هذه الميزة تتطلب اتصالًا بالإنترنت"
    assert_equal "204", Net::HTTP.get_response(URI("#{@origin}/ar/media/268454/segment_notes"), headers.merge("Turbo-Frame" => "notes-list")).code
    assert_equal "403", Net::HTTP.get_response(URI("#{@origin}/ar/desktop/study/268454/notes"), headers.merge("Sec-Fetch-Dest" => "iframe")).code
    state = JSON.parse(get("state", headers).body)
    assert_equal true, state["manual"]
    assert_equal false, state["online"]
  end

  def test_library_is_exclusive_to_the_authorized_window
    assert_equal "403", Net::HTTP.post_form(@launch, @form).code
    assert_equal "403", get("downloads").code
    assert_equal "403", get("state").code
    assert_equal "403", get("audio/268454").code
    assert_equal "403", get("state", "Cookie" => @cookie, "Origin" => "https://example.org").code
    assert_equal "403", get("state", "Cookie" => @cookie, "Host" => "localhost:#{@port}").code
    assert_equal "403", get("downloads", "Cookie" => @cookie, "Sec-Fetch-Dest" => "iframe").code
    assert_equal "403", Net::HTTP.post(URI("#{@origin}/_desktop/control"), '{"action":"remove","id":268454}', "Cookie" => @cookie).code
    result = get("audio/268454", "Cookie" => @cookie, "Range" => "bytes=3-5")
    assert_equal "206", result.code
    assert_equal "def", result.body
    assert_equal "bytes 3-5/8", result["Content-Range"]
    assert_includes get("downloads", "Cookie" => @cookie).body, "Reading &lt;268454&gt;"
  end
end
