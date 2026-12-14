require "rbconfig"

Dir.chdir(File.expand_path("..", __dir__))
bundle = [RbConfig.ruby, "-S", "bundle"]
system(*bundle, "install", exception: true)
require "bundler/setup"
require_relative "ui"
require_relative "shell"
UI.verify
if !Werb.platform.start_with?("linux") && !File.exist?(Gem.win_platform? ? "runtime/ffmpeg.exe" : "runtime/ffmpeg")
  system("bash", "packaging/codecs.sh", exception: true)
end
Shell.build
system(*bundle, "exec", "werb", "dist", exception: true)
if Werb.platform.start_with?("linux")
  version = Werb::Config.load.version
  arch = Werb.platform.end_with?("arm64") ? "arm64" : "amd64"
  system(RbConfig.ruby, "packaging/debian.rb", "dist/faqieh_#{version}_#{arch}.deb", exception: true)
end
