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

  def test_a_delayed_private_transcript_search_stays_local_after_reconnecting
    @app.library.index(268454, "en", [segment(164, "Saved")], "e")
    headers = {"Cookie" => @cookie, "Accept" => "text/html", "Turbo-Frame" => "transcript-segments"}
    path = "/en/media/268454/transcript_segments?language=en&q=saved&audio_version=audio-268454&desktop_saved=1"
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      @catalog.define_singleton_method(:request) do |uri, *|
        raise "Private query left the app" if uri.path.end_with?("/transcript_segments")
        raise Faqieh::Catalog::Offline
      end
      frame = Net::HTTP.get_response(URI(@origin + path), headers)
      assert_includes frame.body, "<mark>Saved</mark>"
      assert_includes frame.body, "data-saved-transcript"
    ensure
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

  def test_a_failed_form_replaces_the_document_but_background_responses_and_downloads_do_not
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      form = URI("#{@origin}/en/users/sign_in")
      headers = {"Cookie" => @cookie, "Origin" => @origin, "Accept" => "text/html"}
      document = ->(response) { Integer(response.body[/data-desktop-document="(\d+)"/, 1]) }
      previous = document.call(get("downloads", headers))
      page = Net::HTTPUnprocessableEntity.new("1.1", "422", "Unprocessable Content")
      page["Content-Type"] = "text/html; charset=utf-8"
      def page.body = "<html lang=\"en\"><body>Try again</body></html>"
      @catalog.define_singleton_method(:request) { |*| page }
      failure = Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "document"))
      assert_equal "422", failure.code
      stamped = page.body.sub("<body>", %(<body data-account-version="#{failure['X-Faqieh-Account-Version']}" data-account-pending>))
      assert_includes failure.body, stamped[/<body.*<\/body>/]
      current = document.call(failure)
      assert_operator current, :>, previous
      # WebKitGTK can omit Fetch Metadata on both a form and a background save.
      previous_form = current
      current = document.call(Net::HTTP.post(form, "", headers))
      assert_operator current, :>, previous_form
      save = Net::HTTP::Patch.new(form, headers.merge("X-Requested-With" => "XMLHttpRequest"))
      assert_equal page.body, Net::HTTP.start(form.host, form.port, nil) { it.request(save, "") }.body
      assert_equal page.body, Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "empty")).body
      turbo = headers.merge("X-Faqieh-Turbo-Visit" => "true")
      assert_equal stamped, Net::HTTP.post(form, "", turbo).body
      assert_equal stamped, Net::HTTP.get_response(form, turbo.merge("X-Sec-Purpose" => "prefetch")).body
      def page.body = '<html><head><!-- <body> --><script>const markup = "<body class=x>"</script></head><body data-private-page>Note</body></html>'
      prefetched = Net::HTTP.get_response(form, turbo.merge("X-Sec-Purpose" => "prefetch"))
      assert_includes prefetched.body, '<!-- <body> --><script>const markup = "<body class=x>"</script>'
      assert_match(/<body data-account-version="\d+" data-account-pending data-private-page>/, prefetched.body)
      assert_equal "403", Net::HTTP.post(form, "", headers.merge("Sec-Fetch-Dest" => "iframe")).code
      error = Net::HTTP.get_response(form, headers)
      assert_equal "422", error.code
      assert_operator document.call(error), :>, current
      current = document.call(error)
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
      assert_operator document.call(fallback), :>, current
      current = document.call(fallback)
      page = Net::HTTPOK.new("1.1", "200", "OK")
      page["X-Faqieh-Desktop"] = "1"
      page["Content-Type"] = "text/plain"
      def page.body = "<html>Example</html>"
      assert_equal page.body, Net::HTTP.get_response(form, headers).body
      page["Content-Type"] = "text/html"
      Net::HTTP.start(form.host, form.port, nil) { it.head(form.path, headers) }
      page["Content-Disposition"] = "attachment"
      assert_equal page.body, Net::HTTP.get_response(form, headers).body
      report = URI("#{@origin}/_desktop/displayed")
      [previous, previous_form, current].each do |number|
        data = JSON.generate(id: "268454", version: "none", document: number, sequence: 1)
        assert_equal number == current, JSON.parse(Net::HTTP.post(report, data, headers).body).fetch("accepted")
      end
    ensure
      @profile.set("offline", "1")
    end
  end

  def test_sign_in_never_forwards_a_pending_recording_inside_a_return_address
    @app.instance_variable_get(:@checks).synchronize do
      @profile.set("offline", "0")
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      forwarded = nil
      @catalog.define_singleton_method(:request) do |uri, *|
        forwarded = uri
        Net::HTTPNoContent.new("1.1", "204", "No Content").tap { it.instance_variable_set(:@read, true) }
      end
      %w[sign_in sign_up].each do |form|
        url = URI("#{@origin}/en/users/#{form}")
        path = "/ar/media/268454?panel=transcript&language=ar&desktop_recording=B&t=32&v=A#segment-17"
        url.query = URI.encode_www_form(return_to: path, locale: "en")
        assert_equal "204", Net::HTTP.get_response(url, "Cookie" => @cookie).code
        assert_equal url.path, forwarded.path
        assert_equal({"return_to" => path.sub("&desktop_recording=B", ""), "locale" => "en"},
          URI.decode_www_form(forwarded.query).to_h)
      end
      url = URI("#{@origin}/ar/users/sign_in")
      media = "/ar/media/268454?q=درس&desktop%5Frecording=B&list=5#segment-1"
      url.query = URI.encode_www_form(return_to: "/ar/users/sign_up?#{URI.encode_www_form(return_to: media)}")
      assert_equal "204", Net::HTTP.get_response(url, "Cookie" => @cookie).code
      nested = URI.decode_www_form(forwarded.query).to_h.fetch("return_to")
      assert_equal "/ar/media/268454?q=درس&list=5#segment-1",
        URI.decode_www_form(URI(nested).query).to_h.fetch("return_to")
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

  def test_offline_reload_respects_the_last_live_recording_even_on_a_bare_url
    url = URI("#{@origin}/en/media/268454")
    headers = {"Cookie" => @cookie, "Accept" => "text/html"}
    @app.instance_variable_get(:@checks).synchronize do
      @app.instance_variable_set(:@home, :ready)
      @app.instance_variable_set(:@online, true)
      page = Net::HTTPOK.new("1.1", "200", "OK")
      page["Content-Type"] = "text/html"
      page["X-Faqieh-Desktop"] = "1"
      page.instance_variable_set(:@read, true)
      page.body = "<html>Live media</html>"
      @catalog.define_singleton_method(:request) { |*| page }
      %w[none replacement audio-268454].each_with_index do |version, index|
        page["X-Faqieh-Audio-Version"] = version
        @profile.set("offline", "0")
        navigation = index.zero? ? headers.merge("Sec-Fetch-Dest" => "empty", "X-Faqieh-Turbo-Visit" => "true") : headers
        response = Net::HTTP.get_response(url, navigation)
        assert_includes response.body, ">Live media</html>"
        assert_equal "strict-origin", response["Referrer-Policy"]
        # Reconnecting refreshes the account controls without changing the player.
        page["X-Faqieh-Audio-Version"] = version == "audio-268454" ? "none" : "audio-268454"
        refresh = headers.merge("Accept" => "*/*")
        assert_equal page.body, Net::HTTP.get_response(url, refresh).body
        assert_equal page.body, Net::HTTP.get_response(url, headers.merge("Sec-Fetch-Dest" => "empty")).body
        prefetch = headers.merge("X-Faqieh-Turbo-Visit" => "true", "X-Sec-Purpose" => "prefetch")
        assert_equal page.body, Net::HTTP.get_response(url, prefetch).body
        # A morph can leave the old player mounted. Go offline before its
        # displayed POST arrives, or with that request lost altogether.
        turbo = headers.merge("Sec-Fetch-Dest" => "empty", "X-Faqieh-Turbo-Visit" => "true")
        assert_equal page.body, Net::HTTP.get_response(url, turbo).body
        @profile.set("offline", "1")
        body = Net::HTTP.get_response(url, headers).body
        assert_equal (version == "audio-268454"), body.include?('data-study="268454"'), version
        link = Net::HTTP.get_response(URI("#{url}?t=42&v=audio-268454"), headers)
        assert_includes link.body, 'data-media-player-start-time-value="42.0"'
        refute_includes Net::HTTP.get_response(URI("#{url}?v=none"), headers).body, 'data-study="268454"'
      end
      refute_includes Net::HTTP.get_response(URI("#{url}?v="), headers).body, 'data-study="268454"'
      # Turbo can render a prefetched page while another poll is outstanding.
      report = URI("#{@origin}/_desktop/displayed")
      generation = ->(response) { Integer(response.body[/data-desktop-document="(\d+)"/, 1]) }
      document = generation.call(get("downloads", headers))
      record = ->(version, sequence, page = document) do
        data = {id: "268454", version:, document: page, sequence:}
        Net::HTTP.post(report, JSON.generate(data), headers.merge("Origin" => @origin))
      end
      accepted = ->(*args) { JSON.parse(record.call(*args).body).fetch("accepted") }
      assert_equal "422", record.call("invalid", 1).code
      assert_equal "422", record.call("none", 0).code
      assert accepted.call("none", 1)
      assert accepted.call("none", 1), "lost acknowledgement"
      version = "a" * 64
      @app.library.run("UPDATE media SET metadata=json_set(metadata,'$.audio_version',?) WHERE id=268454", version)
      # The browser can reload before a source change reaches the proxy.
      assert_includes Net::HTTP.get_response(URI("#{url}?desktop_recording=#{version}"), headers).body, 'data-study="268454"'
      document = generation.call(get("downloads", headers))
      assert accepted.call(version, 3)
      refute accepted.call("none", 2), "late morph after selecting Audio"
      refute accepted.call("none", 3), "conflicting retry"
      assert_equal "200", get("state?reading=268454&displayed=none", headers).code
      refute_includes Net::HTTP.get_response(URI("#{url}?desktop_recording=none"), headers).body, 'data-study="268454"'
      refute_includes Net::HTTP.get_response(URI("#{url}?desktop_recording=#{"b" * 64}"), headers).body, 'data-study="268454"'
      refute_includes Net::HTTP.get_response(URI("#{url}?desktop_recording=#{version}&t=11"), headers).body, 'data-study="268454"'
      assert_includes Net::HTTP.get_response(URI("#{url}?desktop_recording=none&v=#{version}&t=11"), headers).body, 'data-media-player-start-time-value="11.0"'
      assert_includes Net::HTTP.get_response(url, headers).body, 'data-study="268454"'

      # A full visit to a different recording supersedes every request
      # issued from the previous document, including one still in transit.
      @profile.set("offline", "0")
      page.body = '<html lang="en"><head></head><body>Live media</body></html>'
      page["X-Faqieh-Audio-Version"] = "none"
      public_path = nil
      @catalog.define_singleton_method(:request) { |uri, *| public_path = uri.request_uri; page }
      pending = URI("#{url}?panel=transcript&desktop_recording=#{version}&language=ar")
      current = generation.call(Net::HTTP.get_response(pending, headers))
      assert_equal "#{url.path}?panel=transcript&language=ar", public_path
      assert_operator current, :>, document
      refute accepted.call(version, 4)
      assert accepted.call("none", 1, current)
      # The saved reader embeds live study frames in the same window.
      frame = URI("#{@origin}/en/desktop/study/268454/notes")
      ["iframe", nil].each do |destination|
        extra = {"Sec-Fetch-Site" => "same-origin", "Sec-Fetch-Dest" => destination}.compact
        response = Net::HTTP.get_response(frame, headers.merge(extra))
        assert_equal "200", response.code
        refute_includes response.body, "data-desktop-document"
      end
      assert accepted.call("none", 2, current), "iframe did not supersede the top-level document"
      @profile.set("offline", "1")
      refute_includes Net::HTTP.get_response(url, headers).body, 'data-study="268454"'
      assert_includes Net::HTTP.get_response(URI("#{url}?v=#{version}"), headers).body, 'data-study="268454"'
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
