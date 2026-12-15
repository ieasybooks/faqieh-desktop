require "rbconfig"

Dir.chdir(File.expand_path("..", __dir__))
bundle = [RbConfig.ruby, "-S", "bundle"]
system(*bundle, "install", exception: true)
require "bundler/setup"
require_relative "ui"
require_relative "shell"
require_relative "tokenizer"
UI.verify
publish = ENV["FAQIEH_PUBLISH"] == "true"
version = Werb::Config.load.version
if (pem = ENV["UPDATE_PUBLIC_PEM"]) && !pem.empty?
  require "openssl"
  key = OpenSSL::PKey.read(pem)
  abort "Expected Ed25519" unless key.oid == "ED25519"
  File.write("update.pem", key.public_to_pem)
else
  abort "Missing update public key" if publish
  FileUtils.rm_f("update.pem")
end
if !Werb.platform.start_with?("linux") && !File.exist?(Gem.win_platform? ? "runtime/ffmpeg.exe" : "runtime/ffmpeg")
  system("bash", "packaging/codecs.sh", exception: true)
end
if Gem.win_platform?
  compiler = File.join(ENV.fetch("WINDIR"), "Microsoft.NET/Framework64/v4.0.30319/csc.exe")
  output = File.expand_path("runtime/FaqiehUpdate.exe").tr("/", "\\")
  system(compiler, "/nologo", "/target:winexe", "/out:#{output}", "windows-update.cs", chdir: __dir__, exception: true)
end
Tokenizer.build(force: true)
Shell.build
system(*bundle, "exec", "werb", "dist", exception: true)
system(RbConfig.ruby, "packaging/test_runtime.rb", Werb.platform, exception: true)
if Werb.platform.start_with?("linux")
  arch = Werb.platform.end_with?("arm64") ? "arm64" : "amd64"
  system(RbConfig.ruby, "packaging/debian.rb", "dist/faqieh_#{version}_#{arch}.deb", exception: true)
elsif Werb.platform.start_with?("macos") && key
  require_relative "macos"
  MacOS.package(Werb.platform, version, key, publish)
end
