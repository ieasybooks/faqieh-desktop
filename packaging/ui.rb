require "digest"
require "fileutils"
require "json"

module UI
  DIR = File.expand_path("../public/ui", __dir__)
  FILES = %w[ar.html en.html icons.json faqieh.css faqieh-main-arabic-logo.svg faqieh-white-arabic-logo.svg NotoNaskhArabicUI.woff2 NotoNaskhArabicUI-Numerals.woff2].freeze

  def self.verify(dir = DIR)
    manifest = JSON.parse(File.read(File.join(dir, "manifest.json")))
    raise "Unexpected UI version" unless manifest["version"] == 1
    raise "Unexpected UI contents" unless manifest.fetch("files").keys.sort == FILES.sort
    FILES.each do |name|
      file = File.join(dir, name)
      raise "Invalid export: #{name}" if File.symlink?(file) || Digest::SHA256.file(file).hexdigest != manifest["files"][name]
    end
  end

  def self.import(dir)
    verify(dir)
    FileUtils.mkdir_p(DIR)
    (FILES + ["manifest.json"]).each { |name| FileUtils.cp(File.join(dir, name), DIR) }
  end
end

if $PROGRAM_NAME == __FILE__
  ARGV.empty? ? UI.verify : UI.import(ARGV.fetch(0))
end
