require "base64"
require "digest"
require "openssl"
require "fileutils"
require "tmpdir"
require "open3"

module MacOS
  MINIMUM = "15.0"
  SPARKLE = "2.10.0"
  SHA256 = "c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c"
  module_function

  def run(*args)
    system(*args, exception: true)
  end

  def framework(app, key)
    contents = "#{app}/Contents"
    frameworks = "#{contents}/Frameworks"
    archive = "build/Sparkle.tar.xz"
    FileUtils.mkdir_p(frameworks)
    unless File.file?(archive) && Digest::SHA256.file(archive).hexdigest == SHA256
      run("curl", "--fail", "--location", "--retry", "3", "--proto", "=https", "-o", archive,
          "https://github.com/sparkle-project/Sparkle/releases/download/#{SPARKLE}/Sparkle-#{SPARKLE}.tar.xz")
    end
    raise "Sparkle checksum mismatch" unless Digest::SHA256.file(archive).hexdigest == SHA256
    run("tar", "-xf", archive, "-C", frameworks, "./Sparkle.framework")
    run("tar", "-xf", archive, "-C", "build", "./LICENSE")
    FileUtils.cp("build/LICENSE", "#{contents}/Resources/Sparkle-LICENSE.txt")
    run("xcrun", "clang", "-fobjc-arc", "-fmodules", "-Os", "-F#{frameworks}", "-framework", "AppKit",
        "-framework", "Sparkle", "-Wl,-rpath,@executable_path/../Frameworks", "packaging/macos-update.m",
        "-o", "#{contents}/MacOS/FaqiehUpdate")
    value = Base64.strict_encode64(key.public_to_der.byteslice(-32,32))
    run("/usr/libexec/PlistBuddy", "-c", "Add :SUPublicEDKey string #{value}", "#{contents}/Info.plist")
    run("/usr/libexec/PlistBuddy", "-c", "Add :SUEnableAutomaticChecks bool false", "#{contents}/Info.plist")
    run("/usr/libexec/PlistBuddy", "-c", "Add :SUFeedURL string http://127.0.0.1/appcast.xml", "#{contents}/Info.plist")
  end

  def verify_targets(app, arch)
    minimum = IO.popen(["/usr/libexec/PlistBuddy", "-c", "Print :LSMinimumSystemVersion", "#{app}/Contents/Info.plist"], &:read).strip
    raise "Unexpected macOS minimum #{minimum}" unless minimum == MINIMUM
    files = Dir.glob("#{app}/Contents/**/*").select do |path|
      File.file?(path) && !File.symlink?(path) && File.size(path) >= 4 &&
        %w[cffaedfe feedfacf cafebabe bebafeca cafebabf].include?(File.binread(path, 4).unpack1("H*"))
    end
    raise "Missing macOS executables" unless %w[Faqieh werb-serve ruby].all? { |name| files.any? { File.basename(it) == name } }
    files.each do |path|
      commands, ok = Open3.capture2("xcrun", "otool", "-arch", arch, "-l", path)
      target = commands[/^\s*minos\s+([0-9.]+)/, 1] || commands[/cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version ([0-9.]+)/, 1]
      unless ok.success? && target && Gem::Version.new(target) <= Gem::Version.new(MINIMUM)
        raise "Unsupported macOS target #{target.inspect} for #{arch}: #{path}"
      end
    end
    puts "Checked #{files.size} Mach-O targets for #{arch} on macOS #{minimum}"
  end

  def sign(app, identity, keychain: nil)
    if identity
      options = ["codesign", "--force", "--timestamp", "--options", "runtime", "--sign", identity]
      options.push("--keychain", keychain) if keychain
      Dir.glob("#{app}/Contents/**/*").sort.reverse_each do |path|
        next if File.symlink?(path)
        if File.file?(path)
          next if File.size(path) < 4
          next unless %w[cffaedfe feedfacf cafebabe bebafeca cafebabf].include?(File.binread(path, 4).unpack1("H*"))
        else
          next unless path.end_with?(".framework", ".xpc", ".app", ".bundle")
        end
        preserve = path.include?("Sparkle.framework/") ? ["--preserve-metadata=entitlements"] : []
        run(*options, *preserve, path)
      end
      run(*options, app)
    else
      run("codesign", "--force", "--deep", "--sign", "-", app)
    end
    run("codesign", "--verify", "--deep", "--strict", app)
  end

  def disk_image(app, output)
    Dir.mktmpdir do |stage|
      run("ditto", app, "#{stage}/#{File.basename(app)}")
      File.symlink("/Applications", "#{stage}/Applications")
      run("hdiutil", "create", "-ov", "-volname", "Faqieh", "-srcfolder", stage, "-format", "UDZO", output)
    end
  end

  def notarize(archive, target, keychain)
    run("xcrun", "notarytool", "submit", archive, "--keychain", keychain, "--keychain-profile", "faqieh-notary", "--wait")
    run("xcrun", "stapler", "staple", target)
    run("xcrun", "stapler", "validate", target)
  end

  def package(platform, version, identity: nil, keychain: nil)
    app = "build/#{platform}/Faqieh.app"
    dmg = "dist/Faqieh-#{version}-#{platform}.dmg"
    run("/usr/libexec/PlistBuddy", "-c", "Set :LSMinimumSystemVersion #{MINIMUM}", "#{app}/Contents/Info.plist")
    verify_targets(app, platform.delete_prefix("macos-"))
    sign(app, identity, keychain:)
    if identity
      # A copied app may be opened offline, outside the notarized disk image.
      Dir.mktmpdir do |dir|
        archive = File.join(dir, "Faqieh.zip")
        run("ditto", "-c", "-k", "--keepParent", app, archive)
        notarize(archive, app, keychain)
      end
    end
    disk_image(app, dmg)
    return unless identity
    run("codesign", "--force", "--timestamp", "--keychain", keychain, "--sign", identity, dmg)
    notarize(dmg, dmg, keychain)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
    run("spctl", "--assess", "--type", "execute", app)
  end
end

if $PROGRAM_NAME == __FILE__
  platform = ARGV.fetch(2) { "macos-#{IO.popen(%w[uname -m], &:read).strip}" }
  abort "Unsupported Mac architecture" unless %w[macos-arm64 macos-x86_64].include?(platform)
  MacOS.package(platform, ENV.fetch("FAQIEH_VERSION"), identity: ARGV.fetch(0), keychain: ARGV.fetch(1))
end
