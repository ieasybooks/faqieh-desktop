require_relative "lib/faqieh/app"

host, port = ARGV
abort "Expected a loopback address and port from Werb" unless host == "127.0.0.1" && port
profile = Faqieh::Profile.new(ENV["WERB_DATA"] || ENV.fetch("FAQIEH_DATA"))
site = ENV.fetch("FAQIEH_SITE", "https://faqieh.com")
abort "Unsupported site" unless site == "https://faqieh.com" || site.match?(%r{\Ahttps://[\w-]+\.localhost(?::\d+)?\z})

server = WEBrick::HTTPServer.new(BindAddress: host, Port: Integer(port), AccessLog: [], DoNotListen: true,
  MimeTypes: WEBrick::HTTPUtils::DefaultMimeTypes.merge("woff2" => "font/woff2", "js" => "text/javascript"))
catalog = Faqieh::Catalog.new(site, offline: -> { profile.offline? })
app = Faqieh::App.new(server, profile, catalog:)
server.mount "/", Faqieh::App, app
%w[TERM INT].each { |signal| trap(signal) { server.shutdown } }
begin
  app.start
  server.listen(host, Integer(port))
  server.start
ensure
  app.stop
end
