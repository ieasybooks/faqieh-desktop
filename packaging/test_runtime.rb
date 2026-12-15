require "tmpdir"

# Werb's bundled interpreter can resolve standard libraries differently from
# the Ruby running the build. Exercise the installed app's own load path.
if ARGV.first == "--inside"
  require File.expand_path("lib/faqieh/app")
  if Gem.win_platform?
    %w[FaqiehUpdate.exe ffmpeg.exe].each do |helper|
      raise "Missing bundled #{helper}" unless File.file?(File.join("runtime", helper))
    end
  end
  profile = Faqieh::Profile.new(File.join(ENV.fetch("WERB_DATA"), "smoke-#{SecureRandom.hex(6)}"))
  profile.set("offline", "1")
  raise "Cannot read library space" unless Faqieh::Device.free_bytes(profile.directory).positive?
  # Index a timed passage in the disposable profile with the bundled SQLite.
  library = Faqieh::Library.new(profile.library_path)
  begin
    raise "Arabic FTS5 tokenizer unavailable" unless library.arabic_index?
    library.enqueue({"id"=>1, "title"=>"درس", "duration"=>180, "speakers"=>[], "channels"=>[],
                     "audio"=>{"type"=>"audio/webm", "bytes"=>1}})
    library.complete(1, "sample")
    FileUtils.mkdir_p(library.folder(1))
    library.index(1, "ar", [{"start_time"=>164.134, "end_time"=>170, "content"=>"حِفظ القرآن"}], "1")
  ensure
    library.close
  end
  server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, AccessLog: [])
  catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { profile.offline? })
  app = Faqieh::App.new(server, profile, catalog:)
  server.mount "/", Faqieh::App, app
  port = server.config[:Port]
  origin = URI("http://127.0.0.1:#{port}/_desktop/")
  begin
    app.start
    thread = Thread.new { server.start }
    form = File.read(File.join(profile.directory, "tmp", "launch-#{port}.html"))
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
    raise "Missing FTS5 result" unless response.code == "200" && result.include?("<mark>حِفظ القرآن</mark>")
    raise "Lost timed passage" unless result.include?("/_desktop/media/1?t=164.134&panel=transcript&language=ar")
    %w[chrome chrome.js ui/controls.js ui/theme.js].each do |asset|
      response = Net::HTTP.get_response(origin + asset, "Cookie" => cookie)
      raise "Missing desktop control #{asset}" unless response.code == "200" && !response.body.empty?
    end
    puts "Bundled offline pages passed on #{RUBY_PLATFORM}"
  ensure
    server.shutdown
    thread&.join
    app.stop
  end
  exit
end

platform = ARGV.fetch(0)
config = Dir[File.expand_path("../build/#{platform}/**/desktop.conf", __dir__)].find do |file|
  File.file?(File.join(File.dirname(file), "app/server.rb"))
end
abort "Could not locate the Werb app" unless config
root = File.dirname(config)
settings = File.readlines(config, chomp: true).map { it.split("=", 2) }.to_h
Dir.mktmpdir do |tmp|
  data = File.join(tmp, "مكتبة فقيه")
  variables = {"root" => root, "app" => "#{root}/app", "data" => data, "secret" => "disposable"}
  env = settings.fetch("unset").split("|").to_h { [it, nil] }
  env["WERB_DATA"] = data
  settings.each do |key, value|
    next unless key.start_with?("env.")
    env[key.delete_prefix("env.")] = value.gsub(/%\{(\w+)\}/) { variables.fetch($1) }
  end
  ruby = File.join(root, "runtime/bin", Gem.win_platform? ? "ruby.exe" : "ruby")
  system(env, ruby, "-rbundler/setup", File.expand_path(__FILE__), "--inside", chdir: variables["app"], exception: true)
end
