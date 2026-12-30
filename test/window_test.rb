require_relative "test_helper"

class WindowTest < DesktopTest
  def setup
    super
    save
    @library.close
    @profile.set("offline", "1")
    @profile.set("updates_at", Time.now.to_i)
    @server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    @port = @server.config[:Port]
    @catalog = Faqieh::Catalog.new("https://faqieh.test", offline: -> { @profile.offline? })
    @catalog.define_singleton_method(:reachable?) { true }
    # A successful probe also wakes the background feed. Only serve requests
    # for which the test supplies a response.
    @catalog.define_singleton_method(:request) { |*| raise Faqieh::Catalog::Offline }
    @app = Faqieh::App.new(@server, @profile, catalog: @catalog)
    @server.mount "/", Faqieh::App, @app
    @app.start
    @thread = Thread.new { @server.start }
    @origin = "http://127.0.0.1:#{@port}"
    path = File.join(@dir, "tmp", "launch-#{@port}.html")
    @form = {"launch" => File.binread(path)[/name="launch" value="(\w+)"/, 1]}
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

  def test_a_connected_home_page_does_not_report_offline_while_metering_is_pending
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, nil)
      assert @app.online?
      assert @app.send(:state)[:online]
      refute @app.downloads.ready?
    ensure
      @profile.set("offline", "1")
    end
  end

  def test_a_rejected_search_export_is_not_an_outage
    @profile.set("offline", "0")
    @app.instance_variable_set(:@home, :ready)
    @app.instance_variable_set(:@online, true)
    @catalog.define_singleton_method(:request) { |*| raise Faqieh::Catalog::Failure }
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    data = JSON.generate(format: "xlsx", path: "/en/search/export.xlsx?q=lesson")
    response = Net::HTTP.post(URI("#{@origin}/_desktop/export"), data, headers)
    assert_equal "export", JSON.parse(response.body)["error"]
  end

  def test_cold_offline_notes_navigation_shows_local_downloads_without_an_account_check
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    response = Net::HTTP.get_response(URI("#{@origin}/en/notes"), headers)
    assert_equal "200", response.code
    assert_includes response.body, 'data-local="downloads"'
    refute_includes response.body, "data-account-pending"
    refute_includes response.body, "data-private-page"
  end

  def test_fallback_from_a_live_index_uses_a_local_address_for_saved_searches
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    %w[speakers channels playlists].each do |section|
      response = Net::HTTP.get_response(URI("#{@origin}/en/#{section}?q=draft"), headers)
      assert_equal "302", response.code
      assert_equal "/_desktop/#{section}?q=draft", URI(response.fetch("Location")).request_uri
      assert_includes get("#{section}?q=draft", headers).body, 'value="draft"'
    end
  end

  def test_collection_detail_searches_always_land_on_local_addresses_when_offline
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    author = [{"id" => 7, "name" => "Speaker"}]
    @app.library.update_metadata(media.merge("speakers" => author, "channels" => author))
    %w[speakers channels].each do |section|
      {7 => "#{section}?id=7&tab=media&q=offline+only", 8 => "search?q=offline+only"}.each do |id, path|
        uri = URI("#{@origin}/en/#{section}/#{id}?tab=media&q=offline+only")
        response = Net::HTTP.get_response(uri, headers)
        assert_equal "302", response.code
        assert_equal "/_desktop/#{path}", URI(response.fetch("Location")).request_uri
      end
    end
  end

  def test_a_local_search_for_an_unavailable_collection_keeps_the_draft_in_saved_search
    %w[speakers channels playlists].each do |kind|
      response = get("#{kind}?id=9&tab=media&q=private+%26+offline", {"Cookie" => @cookie})
      assert_equal "302", response.code
      assert_equal "/_desktop/search?q=private+%26+offline", URI(response.fetch("Location")).request_uri
      page = get("search?q=private+%26+offline", {"Cookie" => @cookie})
      assert_includes CGI.unescapeHTML(page.body), '"query":"private & offline"'
    end
  end

  def test_search_export_reports_an_outage_before_opening_a_dialog
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    data = JSON.generate(format: "xlsx", path: "/en/search/export.xlsx?q=lesson")
    response = Net::HTTP.post(URI("#{@origin}/_desktop/export"), data, headers)
    assert_equal "503", response.code
    assert_equal "offline", JSON.parse(response.body)["error"]
  end

  def test_a_saved_recording_waiting_for_text_is_not_an_idle_queue
    headers = {"Cookie" => @cookie}
    @profile.set("language", "en")
    @app.library.set("transcripts_after", Time.now.to_i + 120)
    @app.downloads.control("retry_text", 268454)
    state = JSON.parse(get("state", headers).body)
    assert_equal [0, 1], state.values_at("count", "pendingText")
    page = get("queue", headers).body
    assert_includes page, "Media awaiting transcripts (<bdi>1</bdi>)"
    assert_match(/data-idle[^>]+hidden/, page)
    @app.library.run("UPDATE media SET transcript_failed=0")
    assert_equal 0, JSON.parse(get("state", headers).body)["pendingText"]
    refute_match(/data-idle[^>]+hidden/, get("queue", headers).body)
  end

  def test_only_bundled_assets_can_be_revalidated
    headers = {"Cookie" => @cookie}
    style = get("ui/faqieh.css", headers)
    assert_equal "private, no-cache", style["Cache-Control"]
    conditional = headers.merge("If-None-Match" => style.fetch("ETag"))
    assert_equal "304", get("ui/faqieh.css", conditional).code
    assert_equal "200", get("desktop.js", conditional).code
    assert_equal "403", get("ui/faqieh.css", conditional.except("Cookie")).code
    assert_equal "no-store", get("downloads", conditional)["Cache-Control"]
  end

  def test_only_the_local_reader_can_use_saved_audio_and_text_without_a_version
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    id = 268454
    @app.library.index(id, "en", [segment(164, "Saved passage")], "e")
    path = "media/#{id}/transcript_segments?language=en&audio_version="
    refute_includes get(path, headers).body, "Saved passage"
    assert_equal "404", get("audio/#{id}?v=", headers).code
    @app.library.run("UPDATE media SET metadata=json_remove(metadata,'$.audio_version') WHERE id=?", id)
    assert_includes get("media/#{id}?t=164&v", headers).body, "Saved passage"
    assert_includes get(path, headers).body, "Saved passage"
    assert_equal "abcdefgh", get("audio/#{id}?v=", headers).body
    live = Net::HTTP.get_response(URI("#{@origin}/en/#{path}"), headers.merge("Turbo-Frame"=>"transcript-segments"))
    refute_includes live.body, "Saved passage"
  end

  def test_offline_stylesheet_and_live_asset_paths_use_the_same_bundled_fonts
    headers = {"Cookie" => @cookie}
    style = get("ui/faqieh.css", headers)
    refute_includes style.body, "data:font/"
    fonts = style.body.scan(/[\w-]+\.woff2/).uniq
    assert_equal 6, fonts.size
    fonts.each do |name|
      local = get("ui/#{name}", headers)
      live = Net::HTTP.get_response(URI("#{@origin}/assets/#{name.delete_suffix(".woff2")}-abc123.woff2"), headers)
      assert_equal "200", local.code
      assert_equal "wOF2", local.body.byteslice(0, 4)
      assert_equal "200", live.code
      assert_equal Digest::SHA256.hexdigest(local.body), Digest::SHA256.hexdigest(live.body)
    end
  end

  def test_offline_live_and_local_transcript_frames_read_the_same_saved_passage
    @app.library.index(268454, "en", [segment(164, "Saved")], "e")
    headers = {"Cookie" => @cookie, "Accept" => "text/html", "Turbo-Frame" => "transcript-segments"}
    path = "media/268454/transcript_segments?language=en&q=saved"
    [path, "#{path}&audio_version=replaced"].each do |other|
      refute_includes Net::HTTP.get_response(URI("#{@origin}/en/#{other}"), headers).body, "<mark>Saved</mark>"
    end
    path += "&audio_version=audio-268454"
    live = Net::HTTP.get_response(URI("#{@origin}/en/#{path}"), headers)
    assert_equal "200", live.code
    assert_includes live.body, "<mark>Saved</mark>"
    assert_includes live.body, "data-saved-transcript"
    local = get(path, headers).body
    assert_includes local, "<mark>Saved</mark>"
    refute_includes local, "data-saved-transcript"
  end

  def test_offline_writes_return_503_instead_of_204_while_sign_out_still_works
    @profile.set("account", "12")
    @profile.set("cookies", JSON.generate(["remember=demo; Max-Age=3600; Path=/; Secure"]))
    headers = {"Cookie" => @cookie, "Origin" => @origin, "Accept" => "text/html", "X-CSRF-Token" => "tok"}
    [
      [Net::HTTP::Patch, "/en/media/268454/notebook"],
      [Net::HTTP::Post, "/en/media/268454/segment_notes"],
      [Net::HTTP::Post, "/en/media/268454/bookmarks"],
      [Net::HTTP::Patch, "/en/media/268454/playback_progress"]
    ].each do |klass, path|
      req = klass.new(path, headers.merge("Sec-Fetch-Dest" => "empty"))
      response = Net::HTTP.start("127.0.0.1", @port, nil) { it.request(req, "") }
      assert_equal "503", response.code, path
      assert_equal "offline", JSON.parse(response.body)["error"]
      # Without Fetch Metadata (e.g. WebKit), writes must still return 503, never 200 Downloads HTML.
      bare = klass.new(path, headers)
      bare_res = Net::HTTP.start("127.0.0.1", @port, nil) { it.request(bare, "") }
      assert_equal "503", bare_res.code, "bare #{path}"
    end
    # Turbo Stream POSTs also fail with 503, while native non-Turbo form POSTs (e.g. email sign-in)
    # render the HTML offline fallback instead of raw JSON.
    stream_post = Net::HTTP::Post.new("/en/media/268454/segment_notes",
      {"Cookie" => @cookie, "Origin" => @origin, "Accept" => "text/vnd.turbo-stream.html, text/html"})
    assert_equal "503", Net::HTTP.start("127.0.0.1", @port, nil) { it.request(stream_post, "") }.code
    sign_in_post = Net::HTTP::Post.new("/en/users/sign_in",
      {"Cookie" => @cookie, "Origin" => @origin, "Accept" => "text/html,application/xhtml+xml", "Sec-Fetch-Dest" => "document"})
    sign_in_res = Net::HTTP.start("127.0.0.1", @port, nil) { it.request(sign_in_post, "user[email]=a@b.test") }
    assert_equal "200", sign_in_res.code
    assert_includes sign_in_res["Content-Type"], "text/html"
    assert_includes sign_in_res.body, "data-local"
    sign_out = Net::HTTP::Delete.new("/en/users/sign_out", headers)
    response = Net::HTTP.start("127.0.0.1", @port, nil) { it.request(sign_out) }
    assert_equal "303", response.code
    assert_equal "/_desktop/home", URI(response.fetch("Location")).path
    refute JSON.parse(get("state", "Cookie" => @cookie).body)["signedIn"]
  end

  def test_online_local_pages_render_active_tab_live_links_live_search_and_signed_in_sidebar
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      home = Net::HTTPOK.new("1.1", "200", "OK")
      home["Content-Type"] = "text/html; charset=utf-8"
      home["X-Faqieh-Desktop"] = Faqieh::Site::VERSION
      home["X-Faqieh-Account"] = "12"
      home_body = <<~HTML.b
        <!doctype html><html lang="ar"><body>
        <nav id="side-menu-drawer">
          <div class="side-menu-study"><a href="/ar/study">دراستي</a></div>
          <div class="side-menu-admin"><a href="/madmin">الإدارة</a></div>
          <div class="hidden w-full shrink-0 lg:block"><div class="side-menu-user"><span>علي {{title}} \\&amp; \\1</span></div></div>
        </nav>
        </body></html>
      HTML
      notes_body = home_body.sub('<a href="/ar/study">'.b, '<a aria-current="page" href="/ar/study">'.b)
      @catalog.define_singleton_method(:request) do |uri, *|
        body = uri.path == "/ar/notes" ? notes_body : home_body
        home.dup.tap { |res| res.define_singleton_method(:body) { body } }
      end

      # Guest before live visit gets unhidden sign-in link and live search overlay.
      guest = get("downloads", headers)
      assert_includes guest["Content-Security-Policy"], "img-src 'self' data: https:"
      refute_includes guest.body, "<html data-disconnected"
      assert_match(/<a class="side-menu-item[^>]+aria-current="page" href="\/_desktop\/downloads"/, guest.body)
      assert_includes guest.body, 'href="/ar"'
      assert_includes guest.body, 'href="/ar/shorts?from=menu"'
      assert_includes guest.body, 'href="/ar/speakers"'
      assert_includes guest.body, 'href="/ar/search/page"'
      assert_includes guest.body, 'data-global-search-url-value="/ar/search"'
      assert_includes guest.body, 'data-filter-section-url-value="/ar/search/filters/speakers"'
      assert_includes guest.body, 'data-full-search="" href="/ar/search/page"'
      refute_includes guest.body, "data-download-scope"
      assert_includes guest.body, 'data-local-search href="/_desktop/search"'
      assert_includes guest.body, 'href="/ar/users/sign_in?return_to=%2F_desktop%2Fdownloads" data-signin=""'
      refute_match(/data-open-home[^>]+hidden/, guest.body)

      # Bare offline catalog routes redirect to live pages when online, except Turbo-Frame catalog searches.
      %w[speakers channels playlists].each do |section|
        redirect = get(section, headers)
        assert_equal "302", redirect.code
        assert_equal "/ar/#{section}", URI(redirect.fetch("Location")).path
        frame = get(section, headers.merge("Turbo-Frame" => "catalog-results"))
        assert_equal "200", frame.code
        assert_includes frame.body, 'id="catalog-results"'
      end
      assert_equal "302", get("shorts", headers).code
      assert_equal "/ar/shorts?from=menu", URI(get("shorts", headers).fetch("Location")).request_uri

      # Visiting Home caches neutral Arabic Study, Admin and User blocks from binary Net::HTTP bodies;
      # visiting Notes does not overwrite Study with active state.
      live_home = Net::HTTP.get_response(URI("#{@origin}/ar"), headers)
      refute_includes live_home.body, "data-account-pending"
      assert_match(/<body data-account-version="\d+">/, live_home.body)
      Net::HTTP.get_response(URI("#{@origin}/ar/notes"), headers)

      signed_in = get("downloads", headers)
      assert_equal "200", signed_in.code
      body = signed_in.body.force_encoding("UTF-8")
      assert_includes body, '<div class="side-menu-study"><a href="/ar/study">دراستي</a></div>'
      assert_includes body, '<div class="side-menu-admin"><a href="/madmin">الإدارة</a></div>'
      assert_includes body, 'علي {{title}} \&amp; \1'
      assert_includes body, 'data-signout'
      assert_includes body, 'data-signin="" hidden=""'

      # Signing in directly to Settings (with cleared sidebar cache) warms chrome on first render.
      @app.instance_variable_get(:@site).instance_variable_get(:@chrome).clear
      warmed = get("settings", headers)
      assert_equal "200", warmed.code
      assert_includes warmed.body.force_encoding("UTF-8"), '<div class="side-menu-study"><a href="/ar/study">دراستي</a></div>'
      assert_includes warmed.body.force_encoding("UTF-8"), 'علي {{title}} \&amp; \1'

      # English local page with Arabic user name also renders cleanly without encoding errors.
      @profile.set("language", "en")
      english = get("downloads", headers)
      assert_equal "200", english.code
      assert_includes english.body.force_encoding("UTF-8"), 'علي {{title}} \&amp; \1'
      @profile.set("language", "ar")

      # Dedicated offline search page keeps offline scope.
      local_search = get("search", headers).body
      assert_includes local_search, "data-download-scope"
      assert_match(/<a class="side-menu-item[^>]+aria-current="page" href="\/_desktop\/search"/, local_search)

      # A dropped network on /ar/speakers falls back once to /_desktop/speakers?q= without looping.
      @catalog.define_singleton_method(:request) { |*| raise Errno::ECONNREFUSED }
      %w[speakers channels playlists].each do |section|
        dropped = Net::HTTP.get_response(URI("#{@origin}/ar/#{section}"), headers)
        assert_equal "302", dropped.code
        target = URI(dropped.fetch("Location")).request_uri
        assert_equal "/_desktop/#{section}?q=", target
        settled = Net::HTTP.get_response(URI("#{@origin}#{target}"), headers)
        assert_equal "200", settled.code
        assert_includes settled.body, 'id="catalog-results"'
      end
    ensure
      @profile.set("language", "ar")
      @profile.set("offline", "1")
    end
  end

  def test_slow_home_and_sidebar_warming_do_not_block_offline_access
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@online, true)
      @app.instance_variable_get(:@site).instance_variable_set(:@account, "12")
      @app.instance_variable_get(:@site).instance_variable_get(:@chrome).clear
      started, release = Queue.new, Queue.new
      requests = 0
      home = Net::HTTPOK.new("1.1", "200", "OK")
      home["Content-Type"] = "text/html; charset=utf-8"
      home["X-Faqieh-Desktop"] = Faqieh::Site::VERSION
      home["X-Faqieh-Account"] = "12"
      @catalog.define_singleton_method(:request) do |*|
        requests += 1
        started << true
        release.pop
        home.dup.tap { |res| res.define_singleton_method(:body) { "<!doctype html><html><body></body></html>" } }
      end

      # 1. Slow startup /_desktop/prepare: Downloads, state and audio stay responsive and Home is requested only once.
      @app.instance_variable_set(:@home, :unknown)
      preparing = Thread.new { get("prepare", headers) }
      assert started.pop(timeout: 3)
      assert_equal "200", get("downloads", headers).code
      assert_equal "200", get("state", headers).code
      assert_equal "200", get("audio/268454", headers).code
      assert_equal 1, requests
      release << true
      assert_equal "200", preparing.value.code

      # 2. Slow sidebar warming on Settings does not hold the storage lock: state and audio remain responsive.
      @app.instance_variable_get(:@site).instance_variable_get(:@chrome).clear
      warming = Thread.new { get("settings", headers) }
      assert started.pop(timeout: 3)
      assert_equal "200", get("state", headers).code
      assert_equal "200", get("audio/268454", headers).code
      assert_equal "200", get("downloads", headers).code
      assert_equal 2, requests
      release << true
      assert_equal "200", warming.value.code
    ensure
      release << true rescue nil
      @profile.set("offline", "1")
    end
  end

  def test_offline_navigation_only_applies_a_live_timestamp_to_its_recording
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    path = "#{@origin}/en/media/268454?t=82&panel=transcript"
    ["", "&v=other", "&v=", "&v=none"].each do |query|
      response = Net::HTTP.get_response(URI(path + query), headers)
      refute_includes response.body, 'data-media-player-start-time-value="82.0"'
      assert response.code == "302" || response.body.include?("data-library-heading")
    end
    response = Net::HTTP.get_response(URI(path + "&v=audio-268454"), headers)
    assert_includes response.body, 'data-media-player-start-time-value="82.0"'
  end

  def test_only_a_displayed_page_changes_the_library_language
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      page = Net::HTTPOK.new("1.1", "200", "OK")
      page["Content-Type"] = "text/html"
      page["X-Faqieh-Desktop"] = Faqieh::Site::VERSION
      def page.body = "<html>Home</html>"
      @catalog.define_singleton_method(:request) { |*| page }
      assert_includes Net::HTTP.get_response(URI("#{@origin}/en"), headers).body, ">Home</html>"
      assert_equal "en", @profile.language

      # The old sign-in form may refresh and redirect to /ar during sign-in.
      arabic = URI("#{@origin}/ar")
      [{"Accept" => "*/*"}, {"Sec-Fetch-Dest" => "empty"}, {"Turbo-Frame" => "items"},
       {"X-Sec-Purpose" => "prefetch"}, {"Sec-Purpose" => "prefetch;prerender"}].each do |extra|
        assert_equal page.body, Net::HTTP.get_response(arabic, headers.merge(extra)).body
        assert_equal "en", @profile.language, extra.inspect
      end
      turbo = headers.merge("Sec-Fetch-Dest" => "empty", "X-Faqieh-Turbo-Visit" => "true")
      assert_equal page.body, Net::HTTP.get_response(arabic, turbo).body
      assert_equal "ar", @profile.language
    ensure
      @profile.set("offline", "1")
    end
  end

  def test_account_version_stamps_only_html_navigations_and_ignores_head_scripts
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      form = URI("#{@origin}/en/users/sign_in")
      headers = {"Cookie" => @cookie, "Origin" => @origin, "Accept" => "text/html"}
      page = Net::HTTPUnprocessableEntity.new("1.1", "422", "Unprocessable Content")
      page["Content-Type"] = "text/html; charset=utf-8"
      def page.body = "<html lang=\"en\"><body>Try again</body></html>"
      @catalog.define_singleton_method(:request) { |*| page }
      failure = Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "document"))
      assert_equal "422", failure.code
      stamped = page.body.sub("<body>", %(<body data-account-version="#{failure['X-Faqieh-Account-Version']}">))
      assert_equal stamped, failure.body
      refute_includes failure.body, "data-account-pending"
      save = Net::HTTP::Patch.new(form, headers.merge("X-Requested-With" => "XMLHttpRequest"))
      assert_equal page.body, Net::HTTP.start(form.host, form.port, nil) { it.request(save, "") }.body
      assert_equal page.body, Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "empty")).body
      turbo = headers.merge("X-Faqieh-Turbo-Visit" => "true")
      assert_equal stamped, Net::HTTP.post(form, "", turbo).body
      assert_equal stamped, Net::HTTP.get_response(form, turbo.merge("X-Sec-Purpose" => "prefetch")).body
      def page.body = '<html><head><!-- <body> --><script>const markup = "<body class=x>"</script></head><body class="app">Note</body></html>'
      prefetched = Net::HTTP.get_response(form, turbo.merge("X-Sec-Purpose" => "prefetch"))
      assert_includes prefetched.body, '<!-- <body> --><script>const markup = "<body class=x>"</script>'
      assert_match(/<body data-account-version="\d+" class="app">/, prefetched.body)
      assert_equal "403", Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "iframe")).code
      page = Net::HTTPFound.new("1.1", "302", "Found")
      page["Content-Type"] = "text/html"
      page["Location"] = "/en"
      def page.body = "<html>Redirecting</html>"
      assert_equal page.body, Net::HTTP.get_response(form, headers).body
      page["Location"] = "https://other.test/page"
      page["Content-Disposition"] = "attachment"
      fallback = Net::HTTP.get_response(URI("#{@origin}/en/media/268454"), headers)
      assert_equal "200", fallback.code
      assert_nil fallback["Content-Disposition"]
      page = Net::HTTPOK.new("1.1", "200", "OK")
      page["X-Faqieh-Desktop"] = "1"
      page["Content-Type"] = "text/plain"
      def page.body = "<html>Example</html>"
      assert_equal page.body, Net::HTTP.get_response(form, headers).body
      page["Content-Type"] = "text/html"
      Net::HTTP.start(form.host, form.port, nil) { it.head(form.path, headers) }
      page["Content-Disposition"] = "attachment"
      assert_equal page.body, Net::HTTP.get_response(form, headers).body
    ensure
      @profile.set("offline", "1")
    end
  end

  def test_sign_in_redirect_preserves_the_passage_on_the_loopback_origin
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      redirect = Net::HTTPSeeOther.new("1.1", "303", "See Other")
      def redirect.body = ""
      @catalog.define_singleton_method(:request) { |*| redirect }
      form = URI("#{@origin}/en/users/sign_in")
      headers = {"Cookie" => @cookie, "Origin" => @origin, "Content-Type" => "application/x-www-form-urlencoded"}
      path = "/en/media/268454?panel=notes&list=5&language=en&t=23.5&v=A"
      [path, "#{path}#segment-17", "https://faqieh.test#{path}#segment-17"].each do |destination|
        redirect["Location"] = destination
        response = Net::HTTP.post(form, "", headers)
        assert_equal "303", response.code
        assert_equal @origin + destination.delete_prefix("https://faqieh.test"), URI.join(@origin, response.fetch("Location")).to_s
      end
    ensure
      @profile.set("offline", "1")
    end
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

  def test_one_failed_health_check_does_not_discard_an_online_session
    @profile.set("offline", "0")
    @app.probe
    results = [false, true, false, false]
    @catalog.define_singleton_method(:reachable?) { results.shift }
    @app.probe
    assert @app.online?
    @app.probe
    refute @app.online?
    assert_empty results
  end

  def test_one_failed_page_request_does_not_lock_live_drafts
    @profile.set("offline", "0")
    @app.probe
    @catalog.define_singleton_method(:request) { |*| raise SocketError }
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    response = Net::HTTP.post(URI("#{@origin}/en/progress"), "{}", headers)
    assert_equal "503", response.code
    assert JSON.parse(get("state", headers).body)["online"]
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

  %i[manifest body].each do |phase|
    define_method("test_cancelled_seek_releases_a_stalled_#{phase}") do
      started, release, done = Queue.new, Queue.new, Queue.new
      stall = lambda do
        started << true
        Thread.handle_interrupt(Faqieh::Catalog::Cancelled => :on_blocking) { release.pop }
      ensure
        done << true
      end
      row = media(45)
      @catalog.define_singleton_method(:manifest) do |*|
        stall.call if phase == :manifest
        row
      end
      @catalog.define_singleton_method(:request) do |*, &receive|
        raise Faqieh::Catalog::Offline unless receive
        stream = Net::HTTPPartialContent.new("1.1", "206", "Partial Content")
        stream["Content-Length"] = "6"
        stream.define_singleton_method(:read_body) do |&write|
          write.call("abc")
          stall.call if phase == :body
          write.call("def")
        end
        receive.call(stream)
      end
      @profile.set("offline", "0")
      @app.probe
      reader = TCPSocket.new("127.0.0.1", @port)
      reader.write("GET /_desktop/audio/45?v=audio-45 HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\nCookie: #{@cookie}\r\nRange: bytes=2-\r\n\r\n")
      assert started.pop(timeout: 3)
      if phase == :body
        Timeout.timeout(3) do
          assert_match(/206 Partial Content/, reader.gets("\r\n\r\n"))
          assert_equal "abc", reader.read(3)
        end
      end
      reader.close
      assert done.pop(timeout: 2)
    ensure
      reader&.close
      release&.close
    end
  end

  def test_streaming_media_with_no_hosted_audio_is_unavailable
    @catalog.define_singleton_method(:manifest) { |*| {"audio" => nil} }
    @profile.set("offline", "0")
    @app.probe
    assert_equal "404", get("audio/45", "Cookie" => @cookie).code
  end

  def test_live_captions_can_only_play_their_corresponding_recording
    headers = {"Cookie" => @cookie}
    assert_equal "abcdefgh", get("audio/268454?v=audio-268454", headers).body
    assert_equal "404", get("audio/268454?v=replacement", headers).code
    response = get("audio/268454", headers.merge("Range" => "bytes=0-1,4-5"))
    assert_equal "206", response.code
    assert_match %r{multipart/byteranges; boundary=}, response["Content-Type"]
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
    assert_includes page["Content-Security-Policy"], "img-src 'self' data:;"
    assert_includes page.body, "<html data-disconnected"
    assert_includes page.body, 'data-study="268454"'
    assert_includes page.body.force_encoding("UTF-8"), "هذه الميزة تتطلب اتصالًا بالإنترنت"
    assert_equal "204", Net::HTTP.get_response(URI("#{@origin}/ar/media/268454/segment_notes"), headers.merge("Turbo-Frame" => "notes-list")).code
    assert_equal "403", Net::HTTP.get_response(URI("#{@origin}/ar/desktop/study/268454/notes"), headers.merge("Sec-Fetch-Dest" => "iframe")).code
    state = JSON.parse(get("state", headers).body)
    assert_equal true, state["manual"]
    assert_equal false, state["online"]
  end

  def test_restoring_a_different_copy_requires_confirmation_from_the_window
    path = @profile.library_path
    @app.instance_variable_get(:@storage).damaged
    marker = SecureRandom.hex(16)
    File.write(File.join(path, "library.id"), "Faqieh #{marker}")
    catalog = File.join(path, "library.sqlite3")
    File.write(catalog, "damaged")
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    url = URI("#{@origin}/_desktop/library")
    submit = ->(confirmation) do
      response = Net::HTTP.post(url, JSON.generate(action: "restore", confirmation:), headers)
      assert_equal "200", response.code
      JSON.parse(response.body)
    end
    prompt = submit.call(nil)
    assert_equal path, prompt.fetch("folder")
    assert_equal "damaged", File.read(catalog)
    refute_equal marker, @profile.get("library_copy")
    refute submit.call(prompt.fetch("confirmation")).key?("confirmation")
    assert_equal marker, @profile.get("library_copy")
    assert @app.library.saved(268454)
  end

  def test_a_full_drive_explains_how_to_retry_a_library_change
    storage = @app.instance_variable_get(:@storage)
    headers = {"Cookie" => @cookie, "Origin" => @origin}
    url = URI("#{@origin}/_desktop/library")
    cases = [["ar", Errno::ENOSPC, "مساحة التخزين غير كافية"], ["en", SQLite3::FullException, "Not enough space"],
      ["ar", Errno::EACCES, "أذونات المجلد"], ["en", Errno::EPERM, "permissions"], ["en", Errno::EROFS, "permissions"]]
    cases << ["en", Errno::EDQUOT, "Not enough space"] if defined?(Errno::EDQUOT)
    cases << ["en", SQLite3::IOException, "available space"]
    cases.each do |language, error, text|
      @profile.set("language", language)
      storage.define_singleton_method(:restore) { |confirmation:| raise error }
      response = Net::HTTP.post(url, JSON.generate(action: "restore"), headers)
      assert_equal "409", response.code
      body = JSON.parse(response.body)
      assert_equal "library", body.fetch("error")
      assert_includes body.fetch("message"), text
    end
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
