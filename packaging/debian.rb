require "fileutils"
require_relative "../lib/faqieh/release"
require "tmpdir"

module Debian
  DEPENDENCIES = ["libc6 (>= 2.38)", "ca-certificates", "ffmpeg", "zenity", "xdg-utils", "libglib2.0-bin",
                  "gstreamer1.0-plugins-base", "gstreamer1.0-plugins-good",
                  "gstreamer1.0-libav", "gstreamer1.0-pulseaudio"].freeze
  URL = "#{Faqieh::Release::BASE}/"
  SUITE = "latest/download/"
  KEY = "/usr/share/keyrings/faqieh-archive-keyring.gpg"

  def self.build(file, key: nil)
    Dir.mktmpdir do |folder|
      system("dpkg-deb", "--raw-extract", file, folder, exception: true)
      control = File.join(folder, "DEBIAN/control")
      text = File.read(control)
      raise "Missing Werb dependencies" unless text.match?(/^Depends: /)
      text.sub!(/^Depends: .+/) { |line| [line, *DEPENDENCIES].join(", ") }
      text << "Homepage: https://faqieh.com/app\n" unless text.include?("Homepage:")
      File.write(control, text)
      enroll(folder, key) if key
      system("dpkg-deb", "--root-owner-group", "--build", folder, file, exception: true)
    end
  end

  def self.enroll(folder, key)
    write(folder, KEY, File.binread(key))
    write(folder, "/etc/apt/sources.list.d/faqieh.sources", <<~SOURCE)
      Types: deb
      URIs: #{URL}
      Suites: #{SUITE}
      Architectures: amd64 arm64
      Signed-By: #{KEY}
    SOURCE
    write(folder, "/etc/apt/preferences.d/faqieh", <<~PIN)
      Package: faqieh:any
      Pin: release o=Faqieh
      Pin-Priority: 500

      Package: *
      Pin: release o=Faqieh
      Pin-Priority: -1
    PIN
  end

  def self.write(folder, path, value)
    file = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, value)
    File.chmod(0o644, file)
  end
end

if $PROGRAM_NAME == __FILE__
  key = ENV["FAQIEH_APT_KEY"]
  abort "Missing APT signing key" if ENV["FAQIEH_PUBLISH"] == "true" && !key
  Debian.build(ARGV.fetch(0), key:)
end
