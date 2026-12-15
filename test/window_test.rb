require_relative "test_helper"

class WindowTest < DesktopTest
  def setup
    super
    save
    @library.close
    @profile.set("offline", "1")
    @server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    @port = @server.config[:Port]
    @catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { @profile.offline? })
    @catalog.define_singleton_method(:reachable?) { true }
    @app = Faqieh::App.new(@server, @profile, catalog: @catalog)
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

  def test_offline_live_and_local_transcript_frames_read_the_same_saved_passage
    @app.library.index(268454, "en", [segment(164, "Saved")], "e")
    headers = {"Cookie" => @cookie, "Accept" => "text/html", "Turbo-Frame" => "transcript-segments"}
    path = "media/268454/transcript_segments?language=en&q=saved"
    live = Net::HTTP.get_response(URI("#{@origin}/en/#{path}"), headers)
    assert_equal "200", live.code
    assert_includes live.body, "<mark>Saved</mark>"
    assert_includes live.body, "data-saved-transcript"
    local = get(path, headers).body
    assert_includes local, "<mark>Saved</mark>"
    refute_includes local, "data-saved-transcript"
  end

  def test_offline_playlist_link_without_saved_media_redirects_to_downloads
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    url = URI("#{@origin}/ar/playlists/999999")
    response = Net::HTTP.get_response(url, headers)
    assert_equal "302", response.code
    assert_equal "/_desktop/downloads", URI(response.fetch("Location")).path
  end

  def test_offline_playlist_preserves_the_public_destination
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.library.store_playlist({"id"=>7, "title"=>"Series", "media"=>[media.merge("position"=>2)]}, confirm: true)
    assert_includes get("playlists", headers).body, 'href="/ar/playlists/7"'
    response = Net::HTTP.get_response(URI("#{@origin}/ar/playlists/7"), headers)
    assert_equal "/_desktop/playlists?id=7", URI(response.fetch("Location")).request_uri
    assert_includes get("playlists?id=7", headers).body, ">02</bdi>"
  end

  def test_history_for_unavailable_library_pages_returns_to_downloads
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.library.store_playlist({"id"=>7, "title"=>"Unfinished", "media"=>[media(15).merge("position"=>1)]}, confirm: true)
    %w[playlists?id=7 playlists?id=123 speakers?id=123 channels?id=123 media/123?t=34].each do |path|
      response = get(path, headers)
      assert_equal "302", response.code, path
      assert_equal "/_desktop/downloads", URI(response.fetch("Location")).path, path
    end
    assert_equal "200", get("media/268454", headers).code
    assert_equal "404", get("audio/123", headers).code
  end

  def test_offline_pagination_keeps_live_search_ready_to_continue
    id = "global-search-panel-transcript-page-2"
    headers = {"Cookie" => @cookie, "Accept" => "text/html", "Turbo-Frame" => id}
    response = Net::HTTP.get_response(URI("#{@origin}/en/search?q=Saved&page=2"), headers)
    assert_equal "200", response.code
    assert_includes response.body, %(<turbo-frame id="#{id}">)
    assert_includes response.body, "data-deferred-page"
    refute_includes response.body, "data-search-result-kind"
  end

  def test_only_explicit_recent_queries_from_the_current_account_are_remembered
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    recent = -> { CGI.unescapeHTML(get("downloads", headers).body[/data-recent-searches="([^"]*)"/, 1]) }
    get("search/results?tab=media&q=partial", headers)
    assert_equal "[]", recent.call
    post = ->(version, term) {
      Net::HTTP.post(URI("#{@origin}/_desktop/recent"), JSON.generate(accountVersion: version, queries: [term]), headers)
    }
    post.call(0, "one")
    post.call(99, "stale")
    assert_equal '["one"]', recent.call
    assert_equal ["one"], JSON.parse(get("state", headers).body).fetch("recent")
    Net::HTTP.post(URI("#{@origin}/_desktop/signout"), "{}", headers)
    assert_equal "[]", recent.call
    assert_empty JSON.parse(get("state", headers).body).fetch("recent")
  end

  def test_slow_catalog_requests_do_not_block_status_or_saved_audio
    @profile.set("offline", "0")
    @app.probe
    started, release = Queue.new, Queue.new
    @catalog.define_singleton_method(:manifest) do |*|
      started << true
      release.pop
      raise Faqieh::Catalog::Failure
    end
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    calls = %w[download playlist audio/45].map do |path|
      Thread.new do
        if path.start_with?("audio")
          get(path, headers)
        else
          Net::HTTP.post(URI("#{@origin}/_desktop/#{path}"), '{"id":45}', headers)
        end
      end
    end
    Timeout.timeout(5) do
      calls.size.times { started.pop }
      assert JSON.parse(get("state", headers).body)["online"]
      assert_equal "abcdefgh", get("audio/268454", headers).body
      @profile.set("offline", "1")
      refute JSON.parse(get("state", headers).body)["online"]
    end
  ensure
    release&.close
    calls&.each(&:join)
  end

  def test_failed_space_check_leaves_the_window_online
    @profile.set("offline", "0")
    @app.probe
    row = media(45)
    @catalog.define_singleton_method(:manifest) { |*| row }
    missing = File.join(@dir, "missing")
    @app.downloads.define_singleton_method(:check_space) { |_| Faqieh::Device.free_bytes(missing) }
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    response = Net::HTTP.post(URI("#{@origin}/_desktop/download"), '{"id":45}', headers)
    assert_equal "409", response.code
    assert_equal "library", JSON.parse(response.body)["error"]
    assert JSON.parse(get("state", headers).body)["online"]
    refute @app.library.item(45)
  end

  def test_streaming_media_with_no_hosted_audio_is_unavailable
    @catalog.define_singleton_method(:manifest) { |*| {"audio" => nil} }
    @profile.set("offline", "0")
    @app.probe
    assert_equal "404", get("audio/45", "Cookie" => @cookie).code
  end

  def test_seeking_reuses_the_current_stream_without_writing_to_the_library
    calls = []
    @catalog.define_singleton_method(:manifest) do |_, id|
      calls << id
      {"audio" => {"url" => "https://files.faqieh.com/#{id}.webm"}}
    end
    [1, 1, 2].each { |id| assert_equal "/#{id}.webm", @catalog.stream_source(id).path }
    assert_equal [1, 2], calls
    refute @app.library.item(1)
  end

  def test_offline_artwork_and_speaker_lookup_use_their_saved_text_keys
    row = media.merge("image" => "cover", "speakers" => [{"id" => 18, "name" => "Speaker", "image" => "portrait"}])
    pending = row.merge("id" => 1)
    @app.library.enqueue(pending)
    @app.library.update_metadata(pending)
    @app.library.update_metadata(row)
    @catalog.define_singleton_method(:picture) { |_| ["image bytes", "image/png"] }
    @app.library.artwork("media", row, @catalog)
    headers = {"Cookie" => @cookie}
    src = get("downloads", headers).body[%r{/_desktop/(images/[0-9a-f]{64})}, 1]
    refute_nil src
    image = get(src, headers)
    assert_equal "200", image.code
    assert_equal "image/png", image.content_type
    assert_equal "image bytes", image.body
    speakers = get("speakers", headers).body
    assert_includes speakers, "Speaker"
    assert_includes speakers, "/_desktop/#{src}"
    assert_equal [18], JSON.parse(get("available?kind=speakers&ids=18,19", headers).body)
    assert_includes get("search/filters/speakers?term=Speak", headers).body, 'data-label="Speaker"'
  end

  def test_only_recognized_appearance_choices_are_persisted
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    assert_equal "system", JSON.parse(get("state", headers).body)["theme"]
    %w[dark light system].each do |theme|
      Net::HTTP.post(URI("#{@origin}/_desktop/theme"), JSON.generate(theme:), headers)
      assert_equal theme, JSON.parse(get("state", headers).body)["theme"]
    end
    assert_equal "422", Net::HTTP.post(URI("#{@origin}/_desktop/theme"), '{"theme":"unknown"}', headers).code
  end

  def test_local_controls_and_language_survive_repeated_selections
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    %w[theme controls].each do |name|
      assert_equal "text/javascript", get("ui/#{name}.js", headers).content_type
    end
    2.times { Net::HTTP.post(URI("#{@origin}/_desktop/language"), '{"language":"en"}', headers) }
    assert_includes get("downloads", headers).body, 'lang="en" dir="ltr"'
    Net::HTTP.post(URI("#{@origin}/_desktop/language"), '{"language":"ar"}', headers)
    assert_includes get("settings", headers).body, 'lang="ar" dir="rtl"'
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
