require "base64"
require "digest"
require "openssl"
require "fileutils"
require "tmpdir"

module MacOS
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

  def sign(app, identity)
    if identity
      options = ["codesign", "--force", "--timestamp", "--options", "runtime", "--sign", identity]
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

  def package(platform, version, key, publish)
    app = "build/#{platform}/Faqieh.app"
    dmg = "dist/Faqieh-#{version}-#{platform}.dmg"
    identity = ENV.fetch("DEVELOPER_ID") if publish
    framework(app, key)
    sign(app, identity)
    disk_image(app, dmg)
    return unless publish
    run("codesign", "--force", "--timestamp", "--sign", identity, dmg)
    run("xcrun", "notarytool", "submit", dmg, "--keychain-profile", "faqieh-notary", "--wait")
    run("xcrun", "stapler", "staple", dmg)
    run("xcrun", "stapler", "validate", dmg)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
    run("spctl", "--assess", "--type", "execute", app)
  end
end
