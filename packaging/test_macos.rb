require "tmpdir"
require_relative "macos"

# Test the actual disk image after packaging, including the embedded native
# libraries, final signature and the web view from the installed bundle.
images = Dir["dist/Faqieh-#{ENV.fetch("FAQIEH_VERSION")}-macos-*.dmg"]
raise "Expected one disk image" unless images.one?
image = images.first
system("hdiutil", "verify", image, exception: true)
Dir.mktmpdir do |dir|
  mount = File.join(dir, "volume")
  app = File.join(dir, "Faqieh.app")
  Dir.mkdir(mount)
  system("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, image, exception: true)
  begin
    system("ditto", File.join(mount, "Faqieh.app"), app, exception: true)
  ensure
    system("hdiutil", "detach", mount, exception: true)
  end
  MacOS.verify_targets(app, IO.popen(%w[uname -m], &:read).strip)
  system("codesign", "--verify", "--deep", "--strict", app, exception: true)
  system("xcrun", "stapler", "validate", app, exception: true) if ENV["FAQIEH_PUBLISH"] == "true"
  root = File.join(app, "Contents/Resources")
  system(RbConfig.ruby, "packaging/test_runtime.rb", root, exception: true)
  system(RbConfig.ruby, "packaging/test_runtime.rb", root, File.join(app, "Contents/MacOS/Faqieh"), exception: true)
end
