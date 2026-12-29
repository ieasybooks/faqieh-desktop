require_relative "macos"
require "timeout"

def application(path, version, key, marker)
  contents = "#{path}/Contents"
  FileUtils.mkdir_p(["#{contents}/Resources", "#{contents}/MacOS"])
  File.write("#{contents}/Info.plist", <<~XML)
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
      <key>CFBundleName</key><string>FaqiehTrial</string>
      <key>CFBundleIdentifier</key><string>com.faqieh.update.trial</string>
      <key>CFBundleExecutable</key><string>Trial</string>
      <key>CFBundlePackageType</key><string>APPL</string>
      <key>CFBundleVersion</key><string>#{version}</string>
      <key>CFBundleShortVersionString</key><string>#{version}</string>
      <key>LSUIElement</key><true/>
    </dict></plist>
  XML
  source = File.join(File.dirname(path), "trial.c")
  File.write(source, <<~C)
    #include <stdio.h>
    int main() {
      FILE *result = fopen(#{marker.dump}, "w");
      if (!result) return 1;
      fputs("#{version}", result);
      return fclose(result);
    }
  C
  MacOS.run("xcrun", "clang", source, "-o", "#{contents}/MacOS/Trial")
  MacOS.framework(path, key)
  MacOS.sign(path, nil)
end

key = OpenSSL::PKey.generate_key("ED25519")
Dir.mktmpdir("trial-", File.expand_path("build")) do |folder|
  current = "#{folder}/FaqiehTrial.app"
  next_app = "#{folder}/next/FaqiehTrial.app"
  dmg = "#{folder}/next.dmg"
  marker = "#{folder}/launched"
  application(current, "0.0.1", key, marker)
  application(next_app, "0.0.2", key, marker)
  MacOS.disk_image(next_app, dmg)
  FileUtils.remove_entry(File.dirname(next_app))
  [false, true].each do |valid|
    signature = Base64.strict_encode64(key.sign(nil, valid ? File.binread(dmg) : "incorrect"))
    FileUtils.rm_f(marker)
    pid = Process.spawn("#{current}/Contents/MacOS/FaqiehUpdate", current, dmg, "0.0.2", signature, "0", "0")
    Timeout.timeout(100) { Process.wait(pid) }
    expected = valid ? "0.0.2" : "0.0.1"
    Timeout.timeout(20) { sleep 0.2 until File.file?(marker) }
    raise "Unexpected relaunched version" unless File.read(marker) == expected
    puts "Sparkle relaunched #{expected}"
  end
end

if ENV["GITHUB_ACTIONS"] == "true" && ENV["FAQIEH_PUBLISH"] != "true"
  require_relative "test_update"
  WindowUpgrade.macos
end
