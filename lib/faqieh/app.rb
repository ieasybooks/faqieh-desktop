require "webrick"
require "digest"
require_relative "storage"
require_relative "metered_queue"
require_relative "exports"
require_relative "site"
require_relative "browser"
require_relative "updates"
require_relative "stream"
require_relative "view"

module Faqieh
  class App < WEBrick::HTTPServlet::AbstractServlet
    PUBLIC = File.expand_path("../../public", __dir__)
    SPLASH = File.read(File.join(PUBLIC, "splash.html"), encoding: "UTF-8").freeze
    ROOT = "/_desktop"
    ASSETS = %w[playback.mjs study.js desktop.js chrome.js account.js privacy.js desktop.css boot.js].freeze
    # Serve one consistent set of controls and styles until the next launch.
    STATIC = (ASSETS + Dir.glob("ui/*.{js,svg,css,woff2}", base: PUBLIC)).to_h do |name|
      ["/#{name}", File.binread(File.join(PUBLIC, name)).freeze]
    end.freeze
    ETAGS = STATIC.transform_values { %("#{Digest::SHA256.hexdigest(it)}") }.freeze
    FRAME = %r{\A/(?:media/\d+/transcript_segments|playlists/\d+/items)\z}
    SEARCH_FRAME = %r{\A/search/(?:results|filters/(?:speakers|channels|playlists))\z}
    STUDY = %r{\A/(ar|en)/desktop/study/\d+/(?:notes|bookmarks|notebook)\z}
    MEDIA = %r{\A/(?:ar|en)/media/(\d+)\z}
    MODES = %w[GET HEAD].freeze

    def initialize(server, profile, catalog:)
      super(server)
      @server, @profile = server, profile
      @host = "127.0.0.1:#{server.config.fetch(:Port)}"
      @origin = "http://#{@host}"
      @recent = []
      @recordings = {}
      @document = 0
      @display_order = {}
      @launch = SecureRandom.hex(32)
      @session = SecureRandom.hex(32)
      @catalog = catalog
      @site = Site.new(@catalog, profile) { @recent.clear }
      @login = BrowserLogin.new(@catalog.site.origin, server.config[:Port])
      @online = nil
      @home = :unknown
      @cost = MeteredQueue.new
      @updates = Updates.new(profile, online: -> { connected? }, metered: -> { @cost.metered })
      @storage = Storage.new(profile, @catalog, active: -> { @online && online? && !@cost.approval }) do |queue|
        @cost.connect(queue, nil)
      end
      @checks = Mutex.new
      @bootstrap = Mutex.new
      @preparing = Mutex.new
      @dialogs = Mutex.new
      @launch_file = File.join(profile.directory, "tmp", "launch-#{server.config[:Port]}.html")
    end

    def self.get_instance(_, app) = app

    def start
      FileUtils.mkdir_p(File.dirname(@launch_file), mode: 0o700)
      html = splash(<<~HTML)
        <form method="post" action="#{@origin}#{ROOT}/launch">
          <input type="hidden" name="launch" value="#{@launch}">
        </form>
        <script>document.forms[0].submit()</script>
      HTML
      File.write(@launch_file, html, perm: 0o600)
      @monitor = Catalog.worker do
        until @stopping
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @storage.poll
          @probe_due = false
          probe
          if connected? && @home == :failed && Time.now >= @retry_home_at && !@retry&.alive?
            @retry = Catalog.worker { retry_home }
          end
          interval = @online && !@storage.issue ? 5 : 1
          sleep 0.1 until @stopping || @probe_due || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= started + interval
        end
      end
    end

    def stop
      @stopping = true
      FileUtils.rm_f(@launch_file)
      Catalog.stop(@monitor)
      Catalog.stop(@retry)
      @updates.stop
      @storage.stop
      @profile.close
    end

    def library = @storage.library
    def downloads = @storage.downloads
    def connected? = (@online.nil? ? @home == :ready : @online) && !@profile.offline?
    def unavailable? = @home == :incompatible || @home == :failed
    def online? = connected? && !unavailable?

    def probe
      @checks.synchronize do
        # Losing connectivity clears private drafts. Confirm a transient failure first.
        connected = !@profile.offline? && @catalog.reachable?
        if !connected && connected?
          sleep 1.5
          connected = !@stopping && !@profile.offline? && @catalog.reachable?
        end
        connected &&= !@profile.offline?
        if connected && (!@online || !Gem.win_platform? || Time.now >= @next_cost_check)
          cost = Device.metered?
          @next_cost_check = Time.now + 30
        end
        reconnected = connected && @online == false
        @storage.use do
          previous = @cost.metered
          @cost.connect(downloads, cost, reconnect: !@online) if connected
          @stream_approval = nil if connected != @online || previous != @cost.metered
          @online = connected
          downloads.wake if online?
        end
        @updates.poll(reconnected:) if connected?
      end
    end

    def service(req, res)
      res["Cache-Control"] = "no-store"
      res["Referrer-Policy"] = "no-referrer"
      res["X-Content-Type-Options"] = "nosniff"
      res["X-Frame-Options"] = "DENY"
      res["Content-Security-Policy"] = "default-src 'self'; frame-ancestors 'none'; object-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; form-action 'self'"
      raise WEBrick::HTTPStatus::Forbidden unless req["host"] == @host
      return launch(req, res) if req.path == "#{ROOT}/launch"
      return browser_return(req, res) if req.path == "#{ROOT}/oauth/return"
      raise WEBrick::HTTPStatus::Forbidden unless authorized?(req)
      res["X-Frame-Options"] = "SAMEORIGIN" if STUDY.match?(req.path)
      if req.path.start_with?("#{ROOT}/")
        path = utf8(req.path.delete_prefix(ROOT))
        if path == "/update" && req.request_method == "POST"
          begin
            action = JSON.parse(req.body)
            if action["preserved"]
              @updates.show_preserved
            elsif action["show"]
              @updates.show_installer
            elsif action["install"]
              @updates.install
            else
              @updates.poll(manual: true)
            end
            json(res, @updates.state)
          rescue Release::Invalid
            json(res, {error: "update"}, 422)
          end
        elsif path == "/retry" && req.request_method == "POST"
          probe
          prepare(req) if connected? && unavailable?
          @storage.use { json(res, state) }
        elsif path == "/displayed" && req.request_method == "POST"
          # Turbo may reuse a prefetched or cached page without contacting
          # Rails again. A busy library poll must not delay this handoff.
          json(res, {accepted: displayed(JSON.parse(req.body))})
        elsif path == "/offline" && req.request_method == "POST"
          @profile.set("offline", JSON.parse(req.body)["value"] ? "1" : "0")
          if @profile.offline?
            @online = false
            @login.cancel
            @bootstrap.synchronize { @prepared = nil }
          else
            probe
          end
          json(res, {manual: @profile.offline?})
        elsif (path.start_with?("/oauth/") || %w[/signout /external].include?(path)) && req.request_method == "POST"
          account_action(req, res, path)
        elsif path == "/library" && req.request_method == "POST"
          @dialogs.synchronize { change_library(res, JSON.parse(req.body)) }
        elsif path == "/export" && req.request_method == "POST"
          @dialogs.synchronize { export(res, JSON.parse(req.body)) }
        elsif path == "/prepare"
          local(req, res, path)
        elsif req.request_method == "POST" && %w[/download /playlist].include?(path)
          request_download(res, path, JSON.parse(req.body))
        elsif MODES.include?(req.request_method) && path.match?(%r{\A/audio/\d+\z})
          audio(req, res, path.split("/").last.to_i)
        else
          @storage.use { local(req, res, path) }
        end
      else
        live(req, res)
      end
    rescue Site::Incompatible
      @home = :incompatible
      @bootstrap.synchronize { @prepared = nil }
      if req.path == "#{ROOT}/retry"
        @storage.use { json(res, state) }
      elsif req.path == "#{ROOT}/prepare"
        json(res, {error: "incompatible"}, 409)
      else
        redirect(res, "#{ROOT}/downloads")
      end
    rescue Site::Superseded
      res.status = 204
    rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
      @storage.damaged
      json(res, {error: "damaged"}, 409)
    rescue Device::SpaceUnavailable, SQLite3::Exception, Errno::ENOENT, Errno::EACCES, Errno::EROFS => e
      warn "Storage: #{e.class}"
      json(res, {error: "library"}, 409)
    rescue Downloads::NoSpace => e
      json(res, {error: "space", shortfall: e.shortfall}, 409)
    rescue *Catalog::TRANSPORT, Catalog::Failure => e
      warn "Connection: #{e.class}"
      @probe_due = true unless e.is_a?(Catalog::Failure) || e.is_a?(Catalog::Offline)
      if !req.path.start_with?("#{ROOT}/") && req["Accept"].to_s.include?("text/html") && req.request_method == "GET"
        fallback(req, res)
      else
        json(res, {error: "offline"}, 503)
      end
    rescue JSON::ParserError, ArgumentError, KeyError, URI::InvalidURIError => e
      warn "Invalid request: #{e.class}"
      json(res, {error: "invalid"}, 422)
    end

    private

    def authorized?(req)
      return false if req["Origin"] && req["Origin"] != @origin
      return false if !MODES.include?(req.request_method) && req["Origin"] != @origin
      if %w[iframe frame object embed].include?(req["Sec-Fetch-Dest"])
        return false unless req["Sec-Fetch-Dest"] == "iframe" && STUDY.match?(req.path) && req["Sec-Fetch-Site"] == "same-origin"
      end
      req.cookies.any? { |c| c.name == "faqieh_desktop" && c.value == @session }
    end

    def launch(req, res)
      @bootstrap.synchronize do
        raise WEBrick::HTTPStatus::Forbidden unless req.request_method == "POST" && @launch && req.query["launch"] == @launch
        @launch = nil
        FileUtils.rm_f(@launch_file)
      end
      res["Set-Cookie"] = "faqieh_desktop=#{@session}; Path=/; HttpOnly; SameSite=Strict"
      res["Content-Type"] = "text/html; charset=utf-8"
      res.body = splash(%(<script defer src="#{ROOT}/boot.js"></script>))
    end

    def splash(extra)
      SPLASH.sub("</body>") { "#{extra}</body>" }
    end

    def browser_return(req, res)
      raise WEBrick::HTTPStatus::Forbidden unless req.request_method == "GET" && @login.receive(req.query)
      res["Content-Type"] = "text/plain; charset=utf-8"
      res.body = @profile.language == "ar" ? "يمكنك الآن العودة إلى تطبيق فقيه." : "You can now return to Faqieh."
    end

    def account_action(req, res, path)
      data = JSON.parse(req.body || "{}")
      case path
      when "/signout" then sign_out(data["accountVersion"])
      when "/oauth/start"
        raise Catalog::Offline unless online?
        url, attempt = @login.start(data.fetch("provider"), @profile.language)
        Browser.open(url)
        return json(res, {attempt:})
      when "/oauth/status" then return json(res, {status: @login.status(data.fetch("attempt"))})
      when "/oauth/exchange" then return exchange(req, res, data.fetch("attempt"))
      when "/oauth/cancel" then @login.cancel(data.fetch("attempt"))
      when "/external" then Browser.open(data.fetch("url"))
      else raise WEBrick::HTTPStatus::NotFound
      end
      json(res, {})
    end

    def exchange(req, res, attempt)
      raise Catalog::Offline unless online?
      path, grant = @login.take(attempt)
      return json(res, {failed: true}) unless grant
      response = WEBrick::HTTPResponse.new(@server.config)
      @site.visit(req, response, path:, body: JSON.generate(grant))
      json(res, response.status == 200 ? JSON.parse(response.body) : {failed: true})
    end

    def sign_out(version = nil)
      return unless @site.clear(expected: version)
      @login.cancel
      @bootstrap.synchronize { @prepared = nil }
      @site.with_account { @recent.clear }
    end

    def live(req, res)
      # Devise's normal sign-out expires remembered logins on other devices.
      if req.path.match?(%r{\A/(?:ar/|en/)?users/sign_out\z}) && !MODES.include?(req.request_method)
        sign_out
        return redirect(res, "#{ROOT}/home", 303)
      end
      if (font = req.path[%r{\A/assets/([a-zA-Z0-9-]+)-[a-f0-9]+\.woff2\z}, 1]) && STATIC.key?("/ui/#{font}.woff2")
        return asset(req, res, "/ui/#{font}.woff2")
      end
      if req.request_method == "GET" && req.path.match?(%r{\A/(ar|en)/media/\d+/transcript_segments\z}) &&
          req.query["desktop_saved"] == "1"
        return fallback(req, res)
      end
      if @profile.offline? || @online == false || unavailable?
        return fallback(req, res) if req["Accept"].to_s.include?("text/html")
        raise Catalog::Offline
      end
      # Preserve YouTube's required embedding origin without exposing the
      # previous loopback path or query to scripts after a full navigation.
      res["Referrer-Policy"] = "strict-origin"
      prepared = @bootstrap.synchronize do
        value = @prepared
        @prepared = nil
        value
      end
      if prepared && prepared[0] == req.unparsed_uri && req.request_method == "GET"
        cached = prepared.last
        cached.header.each { |name, value| res[name] = value }
        res.status = cached.status
        res.body = cached.body
      else
        @site.visit(req, res)
      end
      # Turbo can install a prefetched body later. Stamp the original
      # response even if sign-out finishes before the first state poll.
      return unless navigation?(req, res)
      if (account = res["X-Faqieh-Account-Version"])
        # Ignore body-like text in the head's scripts and comments. Some
        # minimal responses (such as validation failures) omit the head.
        offset = res.body.index(%r{</head>}i) || 0
        if (tag = res.body.match(/<body(?=[\s>])/i, offset))
          stamp = %( data-account-version="#{Integer(account)}" data-account-pending)
          res.body = res.body.dup.insert(tag.end(0), stamp)
        end
      end
      return if prefetch?(req)
      # A failed form submission (e.g. Devise's 422) replaces the document
      # too. Only a successful page visit changes the language or recording.
      return document(req, res) unless req.request_method == "GET" && res.status == 200
      if (lang = req.path[%r{\A/(ar|en)(?:/|$)}, 1])
        @profile.set("language", utf8(lang)) unless @profile.language == lang
      end
      document(req, res, req.path[MEDIA, 1], res["X-Faqieh-Audio-Version"])
    end

    # A full navigation supersedes in-flight reports from the old window.
    # Turbo can morph around the same player, so the browser confirms which
    # recording survived instead of trusting the incoming page's version.
    def document(req, res, id = nil, version = nil)
      @bootstrap.synchronize do
        if req["X-Faqieh-Turbo-Visit"] == "true"
          @recordings[id] ||= version if id && version
          return
        end
        @document += 1
        @display_order.clear
        @recordings[id] = version if id && version
        res.body = res.body.sub(/<html(?=[\s>])/i, %(<html data-desktop-document="#{@document}"))
      end
    end

    def displayed(data)
      raise ArgumentError unless data.is_a?(Hash)
      id, version, document, sequence = data.values_at("id", "version", "document", "sequence")
      raise ArgumentError unless id.is_a?(String) && id.match?(/\A[1-9]\d*\z/)
      raise ArgumentError unless version.is_a?(String) && version.match?(/\A(?:none|[0-9a-f]{64})\z/)
      raise ArgumentError unless document.is_a?(Integer) && sequence.is_a?(Integer) && sequence.positive?
      @bootstrap.synchronize do
        return false unless document == @document
        last = @display_order.fetch(id, 0)
        # A retry after a lost reply is safe only for the same selection.
        return sequence == last && @recordings[id] == version if sequence <= last
        @display_order[id] = sequence
        @recordings[id] = version
        true
      end
    end

    def prefetch?(req) = req["X-Sec-Purpose"] == "prefetch" || req["Sec-Purpose"].to_s.start_with?("prefetch")

    def navigation?(req, res)
      return false if req.request_method == "HEAD" || [204, 205].include?(res.status) || res.status.between?(300, 399)
      return false unless res["Content-Type"].to_s.match?(%r{\Atext/html\s*(?:;|\z)}i)
      return false if res["Content-Disposition"].to_s.match?(/\Aattachment\b/i)
      # The saved reader embeds live Notes and Bookmarks. Some webviews
      # omit Fetch Metadata, but these routes are always study frames.
      return false if STUDY.match?(req.path)
      return false if req["X-Requested-With"] == "XMLHttpRequest"
      return false if req["Turbo-Frame"]
      # Account refreshes and Turbo both fetch HTML in the background.
      # Only Turbo can install the response in the current document.
      destination = req["Sec-Fetch-Dest"].to_s
      unless destination == "document"
        return false unless req["Accept"].to_s.include?("text/html")
        return false unless destination.empty? || req["X-Faqieh-Turbo-Visit"] == "true"
      end
      res.body.is_a?(String) && res.body.match?(/<html[\s>]/i)
    end

    # WEBrick hands us byte strings, which SQLite would bind as blobs.
    def utf8(value) = value.to_s.dup.force_encoding("UTF-8").scrub

    def local(req, res, path)
      if req.request_method == "POST"
        return action(res, path, JSON.parse(req.body || "{}"))
      end
      raise WEBrick::HTTPStatus::MethodNotAllowed unless MODES.include?(req.request_method)
      case path
      when "/prepare"
        raise Catalog::Offline if @profile.offline?
        json(res, {path: prepare(req)})
      when "/available"
        kind = utf8(req.query["kind"])
        raise ArgumentError unless %w[speakers channels playlists].include?(kind)
        ids = req.query["ids"].to_s.scan(/\d+/).first(200).map(&:to_i)
        json(res, library.available(kind, ids))
      when "/state"
        @storage.poll if @storage.issue == "missing"
        ids = req.query["ids"].to_s.scan(/\d+/).first(200).map(&:to_i)
        if req.query.key?("reading")
          reading = req.query["reading"].to_i
          @disk_id = @stream_approval = nil unless @disk_id == reading
          downloads.feed.reading = reading
        end
        json(res, state.merge(cards: library.cards(ids)))
        @updates.confirm_start
      when %r{\A/images/([0-9a-f]{64})\z}
        digest = $1
        row = library.first("SELECT mime FROM pictures WHERE digest=?", digest) || raise(WEBrick::HTTPStatus::NotFound)
        file(req, res, library.picture_file(digest), row["mime"])
      when *STATIC.keys
        asset(req, res, path)
      when "/shorts"
        redirect(res, online? ? "/#{@profile.language}/shorts" : "#{ROOT}/downloads")
      when "/home"
        redirect(res, online? ? "/#{@profile.language}" : "#{ROOT}/downloads")
      when "/chrome", FRAME, SEARCH_FRAME, %r{\A/(downloads|search|settings|queue|speakers|channels|playlists|media/\d+)\z}
        page(req, res, path)
      else
        raise WEBrick::HTTPStatus::NotFound
      end
    end

    def retry_home
      @preparing.synchronize do
        load_home(Net::HTTP::Get.new("/#{@profile.language}", "Accept" => "text/html")) if @home == :failed && connected?
      end
    rescue Site::Incompatible
      @home = :incompatible
    rescue Site::Superseded, *Catalog::TRANSPORT, Catalog::Failure
      nil
    end

    def prepare(req) = @preparing.synchronize { load_home(req) }

    def load_home(req)
      @home = :loading unless unavailable?
      path = "/#{@profile.language}"
      response = WEBrick::HTTPResponse.new(@server.config)
      @site.visit(req, response, path:, method: "GET")
      unless response.status == 200 && response["Content-Type"].to_s.start_with?("text/html")
        raise Catalog::Failure
      end
      @bootstrap.synchronize { @prepared = [path, response] }
      @home = :ready
      path
    rescue *Catalog::TRANSPORT, Catalog::Failure
      @retry_home_at = Time.now + 10
      @home = :failed unless @home == :incompatible
      raise
    ensure
      @home = :unknown if @home == :loading
    end

    def fallback(req, res)
      frame = utf8(req.path).sub(%r{\A/(?:ar|en)/}, "/")
      if req.request_method == "GET"
        if frame == "/search" && req["Turbo-Frame"]
          # Never append saved matches to the middle of a full catalog list.
          if req.query["page"]
            res["Content-Type"] = "text/html; charset=utf-8"
            id = CGI.escapeHTML(utf8(req["Turbo-Frame"]))
            res.body = %(<turbo-frame id="#{id}"><span data-deferred-page hidden></span></turbo-frame>)
            return
          end
          frame = "/search/results"
        end
        return @storage.use { page(req, res, frame) } if FRAME.match?(frame) || SEARCH_FRAME.match?(frame)
      end
      return res.status = 204 if req["Turbo-Frame"] || req["Sec-Fetch-Dest"] == "empty"
      if (collection = frame.match(%r{\A/(speakers|channels|playlists)(?:/(\d+))?\z}))
        # Keep offline queries under the local origin's reserved path even
        # when a live collection page submitted the search during an outage.
        kind, id = collection.captures
        saved = id && @storage.use { library.available(kind, [id.to_i]).any? }
        params = saved ? {id:, tab: req.query["tab"]}.compact : {}
        params[:q] = req.query["q"] if req.query.key?("q")
        path = if saved || !id
          "#{ROOT}/#{kind}"
        else
          params[:q].to_s.empty? ? "#{ROOT}/downloads" : "#{ROOT}/search"
        end
        return redirect(res, params.empty? ? path : "#{path}?#{URI.encode_www_form(params)}")
      end
      segment = req.path[MEDIA, 1]
      # While a display report is pending the URL carries the selection.
      # Only a real versioned link can authorize a timestamp.
      recording = req.query["desktop_recording"] || @bootstrap.synchronize { @recordings[segment] } if segment
      @storage.use do
        saved = segment && library.saved(segment.to_i)
        # Explicit links identify their own recording, checked by View. Only
        # a bare reload depends on the last live player for this media.
        if req.query.key?("v")
          saved = nil if req.query["v"].to_s.empty? || req.query["v"] == "none"
        elsif req.query["t"] || (saved && recording && recording != JSON.parse(saved["metadata"])["audio_version"])
          saved = nil
        end
        route = saved ? "/media/#{segment}" : "/downloads"
        page(req, res, route)
      end
    end

    def page(req, res, path)
      # A rejected upstream redirect may already have set a 3xx status.
      res.status = 200
      res.header.delete("content-disposition")
      res.header.delete("location")
      res["Content-Type"] = "text/html; charset=utf-8"
      pairs = URI.decode_www_form(req.query_string.to_s)
      params = pairs.group_by(&:first).transform_values { |values| values.map(&:last).join(",") }
      recent, version = @site.with_account { [@recent.dup, it] }
      view = View.new(library, @profile, online?, issue: @storage.issue, journal_path: @storage.journal_path, recent:, version:, request_url: req.unparsed_uri)
      res.body = view.render(path, params)
      document(req, res) if !prefetch?(req) && navigation?(req, res)
    rescue WEBrick::HTTPStatus::NotFound
      # Back and Forward can point into a previous library or a removed download.
      query = params["q"] if %w[/speakers /channels /playlists].include?(path)
      redirect(res, query.to_s.empty? ? "#{ROOT}/downloads" : "#{ROOT}/search?#{URI.encode_www_form(q: query)}")
    end

    def state
      recent, version, signed_in = @site.with_account { [@recent.dup, it, @site.signed_in?] }
      {online: @profile.offline? || unavailable? ? false : connected? || @online, incompatible: @home == :incompatible,
       connected: connected?, loadingHome: @home == :loading, signedIn: signed_in, accountVersion: version, recent:, manual: @profile.offline?, saved: library.any?, lang: @profile.language, theme: @profile.get("theme") || "system",
       issue: @storage.issue, generation: @storage.generation, readonly: @storage.read_only?, moving: @storage.moving, indexing: library.rebuild_progress,
       update: @updates.state, restart: @updates.restart?, count: library.queue_count, pendingText: library.pending_text_count,
       feed: downloads.feed.status, catalogPending: library.catalog_pending?, metered: @cost.metered,
       spaceHeld: downloads.held?, approval: online? && @cost.approval, prompt: @cost.prompt?}
    end

    def export(res, data)
      if data["format"] == "xlsx"
        return json(res, {error: "offline"}, 503) unless online?
        return json(res, Exports.new(library, @catalog, id: nil).search(data.fetch("path")))
      end
      export = @storage.use { Exports.new(library, @catalog, id: Integer(data.fetch("id"))) }
      json(res, export.save(data))
    rescue Exports::Pending
      json(res, {pending: true})
    rescue Catalog::VersionChanged
      json(res, {error: "changed"}, 409)
    rescue Catalog::Offline, EOFError, Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ENETUNREACH, Errno::EHOSTUNREACH
      raise
    rescue Catalog::Failure, IOError, SystemCallError
      json(res, {error: "export"}, 409)
    end

    def change_library(res, data)
      case data.fetch("action")
      when "open", "move", "create"
        folder = Dialog.folder
        return json(res, {canceled: true}) unless folder
        @storage.public_send(data.fetch("action"), folder)
      when "restore"
        prompt = @storage.restore(confirmation: data["confirmation"])
        return json(res, prompt) if prompt
      else raise ArgumentError
      end
      @storage.use { json(res, state) }
    rescue Storage::Blocked, *DownloadSpace::FULL, Errno::EACCES, Errno::EPERM, Errno::EROFS, SQLite3::ReadOnlyException, SQLite3::IOException => e
      reason = case e
      when Storage::Blocked then e.message
      when *DownloadSpace::FULL then "library_full"
      when SQLite3::IOException then "library_io"
      else "library_permission"
      end
      message = View::LABELS.fetch(reason).fetch(@profile.language == "ar" ? 0 : 1)
      message += " #{@storage.journal_path}" if reason == "journal_path" && @storage.journal_path
      json(res, {error: "library", message:}, 409)
    rescue SQLite3::Exception, SystemCallError, ArgumentError, IOError
      json(res, {error: "library"}, 409)
    end

    def request_download(res, path, data)
      raise Catalog::Offline unless online?
      generation = @storage.generation
      kind = path == "/playlist" ? "playlist" : "media"
      record = @catalog.manifest(kind, Integer(data.fetch("id")))
      @storage.use do
        return json(res, {error: "library"}, 409) unless generation == @storage.generation
        return json(res, {error: "readonly"}, 409) if @storage.read_only?
        raise Catalog::Offline unless online?
        return json(res, downloads.offer(record, data["confirmation"])) if kind == "playlist"
        downloads.add(record)
        json(res, state)
      end
    end

    def action(res, path, data)
      if @storage.read_only? && %w[/check /control /remove].include?(path)
        return json(res, {error: "readonly"}, 409)
      end
      case path
      when "/remove"
        ids = Array(data["ids"]).map { Integer(it) }.uniq
        list = Integer(data["playlist"]) if data["playlist"]
        removal = downloads.removal(ids, list, data["confirmation"])
        @cost.reconcile if removal[:accepted]
        return json(res, removal)
      when "/check"
        raise Catalog::Offline unless online?
        downloads.feed.request
        downloads.retry_storage
      when "/stream"
        @stream_approval = Integer(data.fetch("id"))
      when "/metered"
        @cost.respond(data.fetch("approval"), data["approved"])
        downloads.retry_storage
      when "/control"
        downloads.control(data.fetch("action"), Integer(data.fetch("id")), list: data["list"] == true, owner: data["owner"] && Integer(data["owner"]))
        @cost.reconcile
      when "/recent"
        queries = Array(data.fetch("queries")).first(6).map { it.to_s.strip[0,160] }.reject(&:empty?).uniq
        @site.with_account { @recent.replace(queries) if data.fetch("accountVersion").to_s == it.to_s }
      when "/theme"
        theme = data.fetch("theme")
        raise ArgumentError unless %w[system dark light].include?(theme)
        @profile.set("theme", theme)
      when "/language"
        language = data.fetch("language")
        raise ArgumentError unless %w[ar en].include?(language)
        @profile.set("language", language)
      else
        raise WEBrick::HTTPStatus::NotFound
      end
      json(res, state)
    end

    def audio(req, res, id)
      version = req.query["v"]
      @storage.use do
        row = library.saved(id)
        if row && (!version || JSON.parse(row["metadata"])["audio_version"].to_s == version) && library.mounted? && File.file?(library.audio(row))
          @stream_approval = nil
          @disk_id = id
          return file(req, res, library.audio(row), row.fetch("type"))
        end
        # A saved recording without a version can only be played from disk.
        raise WEBrick::HTTPStatus::NotFound if version == "" || !online?
        if @cost.metered && @disk_id == id && @stream_approval != id
          return json(res, {error: "metered"}, 409)
        end
      end
      source = -> { @catalog.stream_source(id, version:) }
      Stream.new(@catalog, server: @server).serve(source, req, res) { @probe_due = true }
    end

    def asset(req, res, path)
      res["Cache-Control"] = "private, no-cache"
      res["ETag"] = ETAGS.fetch(path)
      if req["If-None-Match"] == res["ETag"]
        res.status = 304
        return
      end
      res["Content-Type"] = case File.extname(path)
      when ".js", ".mjs" then "text/javascript"
      when ".css" then "text/css"
      when ".woff2" then "font/woff2"
      when ".svg" then "image/svg+xml"
      end
      res.body = STATIC.fetch(path)
    end

    def file(req, res, name, type = nil)
      raise WEBrick::HTTPStatus::NotFound unless File.file?(name)
      res["Accept-Ranges"] = "bytes"
      begin
        WEBrick::HTTPServlet::DefaultFileHandler.new(@server, name).do_GET(req, res)
      ensure
        res["Content-Type"] = type if type && !res["Content-Type"].to_s.start_with?("multipart/byteranges")
      end
    end

    def json(res, body, status = 200)
      res.status = status
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(body)
    end

    def redirect(res, location, status = 302)
      res.status = status
      res["Location"] = location
      res.body = ""
    end
  end
end
