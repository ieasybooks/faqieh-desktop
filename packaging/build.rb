require "rbconfig"

Dir.chdir(File.expand_path("..", __dir__))
bundle = [RbConfig.ruby, "-S", "bundle"]
system(*bundle, "install", exception: true)
require "bundler/setup"
require_relative "ui"
require_relative "shell"
require_relative "tokenizer"
UI.verify
if Werb.platform.start_with?("macos")
  require_relative "macos"
  ENV["MACOSX_DEPLOYMENT_TARGET"] = MacOS::MINIMUM
end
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
  require "openssl"
  # Keep RubyInstaller's CA bundle with the relocated OpenSSL runtime.
  certificates = [File.join(RbConfig::CONFIG.fetch("prefix"), "ssl/cert.pem"),
                  ENV["SSL_CERT_FILE"], OpenSSL::X509::DEFAULT_CERT_FILE].compact.find { |path| File.file?(path) }
  abort "Missing RubyInstaller CA bundle" unless certificates
  OpenSSL::X509::Store.new.add_file(certificates)
  FileUtils.cp(certificates, "runtime/cert.pem")
  compiler = File.join(ENV.fetch("WINDIR"), "Microsoft.NET/Framework64/v4.0.30319/csc.exe")
  output = File.expand_path("runtime/FaqiehUpdate.exe").tr("/", "\\")
  system(compiler, "/nologo", "/codepage:65001", "/target:winexe", "/reference:Microsoft.CSharp.dll", "/out:#{output}", "windows-update.cs", chdir: __dir__, exception: true)
end
Tokenizer.build(force: true)
Shell.build
system(*bundle, "exec", "werb", "dist", exception: true)
system(RbConfig.ruby, "packaging/test_runtime.rb", Werb.platform, exception: true)
if Werb.platform.start_with?("linux")
  arch = Werb.platform.end_with?("arm64") ? "arm64" : "amd64"
  system(RbConfig.ruby, "packaging/debian.rb", "dist/faqieh_#{version}_#{arch}.deb", exception: true)
elsif Werb.platform.start_with?("macos")
  # The publishing job retrieves credentials only after the build finishes.
  MacOS.framework("build/#{Werb.platform}/Faqieh.app", key) if key
  FileUtils.rm_f("dist/Faqieh-#{version}-#{Werb.platform}.dmg")
  MacOS.package(Werb.platform, version) unless publish
end
