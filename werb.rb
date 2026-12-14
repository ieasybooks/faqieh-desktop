Werb.configure do |app|
  app.name = "Faqieh"
  app.identifier = "com.faqieh.desktop.online"
  app.version = ENV.fetch("FAQIEH_VERSION", "0.0.1")

  app.bundle ignore: %w[
    /packaging /bin /README.md /CHANGELOG.md /.gitignore
    /release-please-config.json /.release-please-manifest.json
  ] if app.respond_to?(:bundle)
  app.server = "bundle exec ruby server.rb 127.0.0.1 %{port}"

  app.icon = "public/icon.png"
  app.splash html: "public/splash.html"
  app.window width: 1280, height: 800, min_width: 1024, min_height: 640
  app.macos sign: false
end
