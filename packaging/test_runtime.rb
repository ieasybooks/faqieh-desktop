require "tmpdir"
require "securerandom"

# Werb's bundled interpreter can resolve standard libraries differently from
# the Ruby running the build. Exercise the installed app's own load path.
if ARGV.first == "--inside"
  require File.expand_path("lib/faqieh/app")
  tls = Faqieh::Device.https
  raise "Missing TLS trust store" unless File.size?(tls.fetch(:ca_file)) && tls[:verify_mode] == OpenSSL::SSL::VERIFY_PEER
  OpenSSL::X509::Store.new.add_file(tls[:ca_file])
  if ENV["GITHUB_ACTIONS"] == "true" && !ARGV[1]
    Net::HTTP.start("github.com", 443, **tls, open_timeout: 10, read_timeout: 10) do |http|
      raise "No verified HTTPS connection from the bundle" unless http.peer_cert
    end
  end
  if Gem.win_platform?
    %w[FaqiehUpdate.exe ffmpeg.exe].each do |helper|
      raise "Missing bundled #{helper}" unless File.file?(File.join("runtime", helper))
    end
  end
  profile = Faqieh::Profile.new(File.join(ENV.fetch("WERB_DATA"), "smoke-#{SecureRandom.hex(6)}"))
  profile.set("offline", "1")
  profile.set("library", File.join(profile.directory, "مكتبة فقيه"))
  raise "Cannot read library space" unless Faqieh::Device.free_bytes(profile.directory).positive?
  # Index a timed passage in the disposable profile with the bundled SQLite.
  library = Faqieh::Library.new(profile.library_path)
  begin
    raise "Arabic FTS5 tokenizer unavailable" unless library.arabic_index?
    # A silent PCM track exercises seeking and playback without a microphone,
    # external media, or sound on a tester's computer.
    duration = 220
    size = duration * 8000
    wav = "RIFF" + [36 + size].pack("V") + "WAVEfmt " + [16, 1, 1, 8000, 8000, 1, 8].pack("VvvVVvv") +
      "data" + [size].pack("V") + "\x80".b * size
    library.enqueue({"id"=>1, "audio_version"=>"test-wav", "title"=>"درس", "duration"=>duration, "speakers"=>[], "channels"=>[],
                     "audio"=>{"type"=>"audio/wav", "bytes"=>wav.bytesize}})
    FileUtils.mkdir_p(library.folder(1))
    File.binwrite(library.audio(library.item(1)), wav)
    library.complete(1, Digest::SHA256.hexdigest(wav))
    segments = 12.times.map do |n|
      {"start_time"=>164.134 + n, "end_time"=>165.134 + n, "content"=>"حِفظ القرآن"}
    end
    library.index(1, "ar", segments, "1")
    if ARGV[1]
      # The first generated tone track from the bilingual sample library.
      track = File.binread(File.join(__dir__, "sample.webm"))
      library.enqueue({"id"=>2, "audio_version"=>"test-webm", "title"=>"اختبار النغمات", "duration"=>20, "speakers"=>[], "channels"=>[],
                       "audio"=>{"type"=>"audio/webm", "bytes"=>track.bytesize}})
      FileUtils.mkdir_p(library.folder(2))
      File.binwrite(library.audio(library.item(2)), track)
      library.complete(2, Digest::SHA256.hexdigest(track))
      library.index(2, "ar", [{"start_time"=>4, "end_time"=>9, "content"=>"النغمة الثانية · 330 هرتز"}], "1")
      library.index(2, "en", [{"start_time"=>9, "end_time"=>14, "content"=>"Third tone"}], "1")
      output = File.join(profile.directory, "clip.mp3")
      dialog = Object.new
      dialog.define_singleton_method(:save) { |_| output }
      export = Faqieh::Exports.new(library, nil, id: 2, dialog:)
      export.save({"format"=>"mp3", "start"=>4, "end"=>7})
      raise "Missing MP3 export" unless File.size?(output).to_i > 1024
    end
  ensure
    library.close
  end
  requests = []
  submissions = 0
  empty_responses = {1 => 204, 2 => 205}
  polls = {204 => 0, 205 => 0}
  server = Faqieh::LoopbackServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [],
    RequestCallback: ->(req, res) {
      request = "#{req.request_method} #{req.path}"
      requests << request unless requests.include?(request)
      if request == "GET /_desktop/state" && (code = empty_responses[submissions])
        # Only requests carrying the POST response's cookie can prove
        # recovery. Leave the app's authorization and state handler intact.
        received = req.cookies.any? { |c| c.name == "window_no_content" && c.value == code.to_s }
        if received
          res["X-Window-After-Empty"] = code.to_s
          polls[code] += 1
        end
        warn "State request #{polls[code]} after #{code}, receipt=#{received} at #{Time.now.utc}" if polls[code] <= 3
      end
    },
    MimeTypes: WEBrick::HTTPUtils::DefaultMimeTypes.merge("woff2" => "font/woff2", "js" => "text/javascript"))
  catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { profile.offline? })
  app = Faqieh::App.new(server, profile, catalog:)
  server.mount "/", Faqieh::App, app
  port = server.config[:Port]
  origin = URI("http://127.0.0.1:#{port}/_desktop/")
  begin
    app.start
    if (shell = ARGV[1])
      # Inject assertions only in this disposable server. Nothing from packaging/
      # is shipped, and the normal launch form and session checks still run.
      status = []
      stream = RUBY_PLATFORM.include?("linux")
      if stream
        require_relative "test_stream"
        StreamFixture.mount(server, StreamFixture.recording(profile.directory))
      end
      input_port = ENV["FAQIEH_TEST_INPUT_PORT"]
      if input_port
        require_relative "test_sign_in"
        account = Faqieh::Database.new(nil, nil)
        SignInFixture.mount(server, account)
      end
      driver = nil
      # Submit once with the module response still on the wire, then keep
      # evaluation pending until the original form has recovered its polls.
      cold_controls = false
      requested = Queue.new
      submitted = Queue.new
      server.mount_proc("/window-controls") do |_, res|
        raise "Missing cold controls request" unless requested.pop(timeout: 8)
        res.body = "pending"
      end
      server.mount_proc("/_desktop/chrome.js") do |req, res|
        warn "Window controls request #{req.request_uri.path} #{req.query_string}" if cold_controls || req.query_string
        if cold_controls
          cold_controls = false
          requested << true
          raise "Sign-in never submitted" unless submitted.pop(timeout: 10)
          # A retry after a timed-out request cannot prove this overlap.
          status << "controls-pending-at-submit"
        end
        res["Content-Type"] = "text/javascript; charset=utf-8"
        res["Cache-Control"] = "no-store"
        res.body = <<~JS
          if (location.pathname === '/en/users/sign_in' && !document.querySelector('form[data-retry]')) {
            await (window.pendingControls ||= new Promise(resolve => {
              window.finishControls = resolve;
              window.dispatchEvent(new Event('loading-controls'));
            }));
          }
        JS
        res.body << File.read("public/chrome.js")
      end
      server.mount_proc("/_desktop/desktop.js") do |_, res|
        res["Content-Type"] = "text/javascript; charset=utf-8"
        res.body = File.read(File.join(__dir__, "test_window.js")) + "\n;" + File.read("public/desktop.js") +
          "\nif (location.pathname !== '/en/users/sign_in') document.addEventListener('turbo:load', () => testWindow(#{!input_port.nil?}, #{stream}));"
      end
      server.mount_proc("/en/users/sign_in") do |req, res|
        res["Cache-Control"] = "no-store"
        if req.request_method == "POST"
          raise "Missing form input" unless req.query["email"] == "reader@example.test"
          if (previous = empty_responses[submissions])
            raise "Premature sign-in retry" unless status.last == "account-polling-#{previous}"
          end
          submissions += 1
          submitted << true if submissions == 1
          case submissions
          when 1, 2
            res.status = empty_responses.fetch(submissions)
            res["Set-Cookie"] = "window_no_content=#{res.status}; HttpOnly; SameSite=Strict; Path=/"
            warn "Sign-in form returned #{res.status} at #{Time.now.utc}"
            next
          when 3
            res.status = 422
          when 4
            res.status = 303
            res["Location"] = "/window-signed-in"
            next
          else raise "Unexpected extra sign-in submission"
          end
        else
          cold_controls = true
          res["Set-Cookie"] = "window_no_content=; HttpOnly; Max-Age=0; Path=/"
        end
        res["Content-Type"] = "text/html; charset=utf-8"
        res.body = <<~HTML
          <!doctype html><html lang="en"><head><title>Sign in</title><script defer src="/_desktop/desktop.js"></script></head>
          <body><nav data-desktop-navigation></nav>
          <form method="post" action="/en/users/sign_in" #{"data-retry" if res.status == 422}>
            <input name="email" type="email" required value="#{"reader@example.test" if res.status == 422}"><button>Sign in</button>
          </form></body></html>
        HTML
      end
      server.mount_proc("/window-signed-in") do |req, res|
        raise "Expected a redirected GET" unless req.request_method == "GET" && submissions == 4
        res["Content-Type"] = "text/html; charset=utf-8"
        res.body = '<!doctype html><title>Signed in</title><script>fetch("/window-test?step=sign-in-retry")</script>'
      end
      server.mount_proc("/window-test") do |req, res|
        if req.query["step"].start_with?("account-polling-")
          code = empty_responses.fetch(submissions)
          raise "Missing sign-in receipt" unless req.cookies.any? { |c| c.name == "window_no_content" && c.value == code.to_s }
          warn "Sign-in recovery after #{code}: visibility=#{req.query["visibility"]}, frame suspended=#{req.query["suspended"]}"
          if req.query["visibility"] == "visible" && req.query["suspended"] != "true"
            raise "Missing suspended-frame poll after #{code}"
          end
        end
        status << req.query.fetch("step")
        warn "Native window reached #{status.last} at #{Time.now.utc}"
        if input_port && status == ["downloads"]
          driver = Process.spawn("node", File.join(__dir__, "test_webview2.cjs"), input_port, origin.to_s)
        end
        res.body = "ok"
      end
    end
    thread = Thread.new { server.start }
    if shell
      # In URL mode Werb defaults to the host:port as its window title. That
      # colon is illegal in the WebView2 data folder, which uses the title.
      root = File.expand_path("..")
      # Linux also runs all stream interruptions before the 35-second
      # playback check. Leave time for two polls after each empty response.
      seconds = stream ? 150 : 110
      env = {"FAQIEH_DATA"=>profile.directory, "WERB_QUIT_AFTER"=>input_port ? "45" : seconds.to_s, "WERB_DEBUG"=>"1",
             "WERB_CONFIG"=>File.join(root, "desktop.conf")}
      if Gem.win_platform? && !input_port
        # WebView2's child processes can keep cache files open after the shell
        # exits. Let the disposable runner clean up its separate browser cache.
        cache = File.join(ENV.fetch("RUNNER_TEMP", profile.directory), "WebView2-#{SecureRandom.hex(6)}")
        env["WEBVIEW2_USER_DATA_FOLDER"] = cache.tr("/", "\\")
      end
      system(env, shell, "http://127.0.0.1:#{port}/", chdir: root, exception: true)
      clicked = !input_port || (driver && Process.wait2(driver).last.success?)
      expected = %w[downloads fonts search wav webm-ar webm-en controls-pending-at-submit
                    account-polling-204 account-polling-205 sign-in-retry]
      expected.insert(1, "sign-in") if input_port
      expected.insert(1, "stream") if stream
      unless clicked && submissions == 4 && polls.values.all? { it >= 2 } && status == expected
        raise "Offline window failed: #{status.inspect}, polls after sign-in: #{polls}, requests: #{requests.inspect}"
      end
      puts "Native window on #{RUBY_PLATFORM}: #{status.join(", ")}"
      exit
    end
    form = File.binread(File.join(profile.directory, "tmp", "launch-#{port}.html"))
    launch = Net::HTTP.post_form(origin + "launch", "launch" => form[/name="launch" value="(\w+)"/, 1])
    cookie = launch.fetch("Set-Cookie").split(";").first
    ["downloads", "settings", "queue", "search?q=paper%26ink&speaker_ids%5B%5D=1&speaker_ids%5B%5D=2"].each do |page|
      response = Net::HTTP.get_response(origin + page, "Cookie" => cookie)
      raise "Failed to open #{page}: HTTP #{response.code}" unless response.code == "200" && response.body.include?("data-local")
      next unless page.start_with?("search")
      state = JSON.parse(CGI.unescapeHTML(response.body[/data-search-page-state="([^"]+)"/, 1]))
      raise "Query missing" unless state.fetch("query") == "paper&ink"
      speakers = state.dig("filters", "selection", "speakers")
      raise "Lost speaker filters" unless speakers.map(&:first) == %w[1 2]
    end
    query = URI.encode_www_form("q"=>"حفظ قرآن", "tab"=>"transcript")
    response = Net::HTTP.get_response(origin + "search/results?#{query}", "Cookie" => cookie)
    result = CGI.unescapeHTML(response.body.force_encoding("UTF-8"))
    raise "Missing FTS5 results" unless response.code == "200" && result.scan("<mark>حِفظ القرآن</mark>").size == 10
    raise "Lost timed passage" unless result.include?("/_desktop/media/1?t=164.134&panel=transcript&language=ar")
    next_page = result[/<turbo-frame [^>]*src="([^"]+)"[^>]*loading="lazy"/, 1]
    raise "No second page" unless next_page&.start_with?("/_desktop/search/results?")
    page = Net::HTTP.get_response(origin + next_page, "Cookie" => cookie)
    rest = page.body.force_encoding("UTF-8")
    raise "Bad second page" unless page.code == "200" && rest.scan("<mark>حِفظ القرآن</mark>").size == 2 &&
      !rest.include?('id="global-search-panel-transcript-page-3"') && !rest.include?("t=164.134")
    %w[chrome chrome.js ui/controls.js ui/theme.js].each do |asset|
      response = Net::HTTP.get_response(origin + asset, "Cookie" => cookie)
      raise "Missing desktop control #{asset}" unless response.code == "200" && !response.body.empty?
    end
    puts "Bundled offline pages passed on #{RUBY_PLATFORM}"
  ensure
    server.shutdown
    thread&.join
    account&.close
    app.stop
  end
  exit
end

target = ARGV.fetch(0)
configs = File.directory?(target) ? [File.expand_path("desktop.conf", target)] : Dir[File.expand_path("../build/#{target}/**/desktop.conf", __dir__)]
config = configs.find do |file|
  File.file?(File.join(File.dirname(file), "app/server.rb"))
end
abort "Could not locate the Werb app" unless config
# Werb restricts Ruby's load path to the real bundle directory. On macOS
# temporary installations under /var resolve to /private/var.
root = File.realpath(File.dirname(config))
settings = File.readlines(config, chomp: true).map { it.split("=", 2) }.to_h
Dir.mktmpdir do |tmp|
  data = ARGV[1] ? tmp : File.join(tmp, "مكتبة فقيه")
  variables = {"root" => root, "app" => "#{root}/app", "data" => data, "secret" => "disposable"}
  env = settings.fetch("unset").split("|").to_h { [it, nil] }
  env["WERB_DATA"] = data
  env["SSL_CERT_FILE"] = env["SSL_CERT_DIR"] = nil
  settings.each do |key, value|
    next unless key.start_with?("env.")
    env[key.delete_prefix("env.")] = value.gsub(/%\{(\w+)\}/) { variables.fetch($1) }
  end
  ruby = File.join(root, "runtime/bin", Gem.win_platform? ? "ruby.exe" : "ruby")
  args = ARGV[1] ? [File.realpath(ARGV[1])] : []
  if ARGV[1] && !Gem.win_platform?
    # Launch the real bundled server, independently of the URL-mode web view tests.
    token = SecureRandom.hex(16)
    home = File.join(tmp, "home")
    Dir.mkdir(home)
    env_boot = {"HOME"=>home, "XDG_DATA_HOME"=>home, "FAQIEH_UPDATE_START"=>token,
                "FAQIEH_SITE"=>"https://offline.localhost", "WERB_QUIT_AFTER"=>"15"}
    system(env_boot, args.first, chdir: root, exception: true)
    profile = RUBY_PLATFORM.include?("darwin") ? File.join(home, "Library/Application Support") : home
    marker = File.join(profile, settings.fetch("identifier"), "tmp", "started-#{token}")
    raise "Bundled app did not start" unless File.file?(marker)
  end
  system(env, ruby, "-rbundler/setup", File.expand_path(__FILE__), "--inside", *args, chdir: variables["app"], exception: true)
end
