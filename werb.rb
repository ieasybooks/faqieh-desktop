require "json"

Werb.configure do |app|
  app.name = "Faqieh"
  app.identifier = "com.faqieh.desktop.online"
  app.version = ENV.fetch("FAQIEH_VERSION") do
    version = JSON.parse(File.read(File.join(__dir__, ".release-please-manifest.json"))).fetch(".")
    # Release Please rewrites quoted version numbers in this file.
    if version.split(".").all?("0")
      JSON.parse(File.read(File.join(__dir__, "release-please-config.json"))).fetch("initial-version")
    else
      version
    end
  end

  ignore = %w[
    /packaging /bin /README.md /CHANGELOG.md /.gitignore /test /docs
    /release-please-config.json /.release-please-manifest.json
  ]
  ignore << "/runtime" if RUBY_PLATFORM.include?("linux")
  app.bundle ignore: ignore
  app.server = "bundle exec ruby server.rb 127.0.0.1 %{port}"

  app.icon "public/icon.png", windows: "packaging/icon.ico"
  app.splash html: "public/splash.html"
  app.window width: 1280, height: 800, min_width: 1024, min_height: 640
  app.macos sign: false
end
