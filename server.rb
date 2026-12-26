require_relative "lib/faqieh/app"

host, port = ARGV
abort "Expected a loopback address and port from Werb" unless host == "127.0.0.1" && port
directory = ENV["WERB_DATA"] || ENV.fetch("FAQIEH_DATA")
site = ENV.fetch("FAQIEH_SITE", "https://faqieh.com")
abort "Unsupported site" unless site == "https://faqieh.com" || site.match?(%r{\Ahttps://[\w-]+\.localhost(?::\d+)?\z})

server = Faqieh::LoopbackServer.new(BindAddress: host, Port: Integer(port), AccessLog: [], DoNotListen: true,
  MimeTypes: WEBrick::HTTPUtils::DefaultMimeTypes.merge("woff2" => "font/woff2", "js" => "text/javascript"))
%w[TERM INT].each { |signal| trap(signal) { server.shutdown } }
begin
  begin
    profile = Faqieh::Profile.new(directory, wait: 5)
    catalog = Faqieh::Catalog.new(site, offline: -> { profile.offline? })
    app = Faqieh::App.new(server, profile, catalog:)
    server.mount "/", Faqieh::App, app
    app.start
  rescue Faqieh::Profile::InUse
    notice = File.join(directory, "tmp", "launch-#{port}.html")
    FileUtils.mkdir_p(File.dirname(notice), mode: 0o700)
    File.write(notice, <<~HTML, perm: 0o600)
      <!doctype html><meta charset="utf-8"><title>فقيه · Faqieh</title>
      <style>body{font:1.25rem system-ui;text-align:center;margin:35vh auto;color:#082825}</style>
      <p lang="ar" dir="rtl">فقيه مفتوح بالفعل. يمكنك إغلاق هذه النافذة والعودة إلى النافذة الأولى.</p>
      <p lang="en">Faqieh is already open. Close this window and return to the first one.</p>
    HTML
  end
  server.listen(host, Integer(port))
  server.start
ensure
  app&.stop
  FileUtils.rm_f(notice) if notice
end
