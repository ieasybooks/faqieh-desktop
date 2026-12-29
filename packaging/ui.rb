require "digest"
require "fileutils"
require "json"

module UI
  DIR = File.expand_path("../public/ui", __dir__)
  FILES = %w[ar.html en.html ar-search.html en-search.html components.json icons.json portraits.json faqieh.css controls.js theme.js
    Gilroy-Regular.woff2 Gilroy-Bold.woff2 ThmanyahSerifDisplay-Medium.woff2
    sacred-landmarks-wide-v3.svg sacred-landmarks-tall-v3.svg Kitab-Regular.woff2 faqieh-main-arabic-logo.svg faqieh-white-arabic-logo.svg NotoNaskhArabicUI.woff2 NotoNaskhArabicUI-Numerals.woff2].freeze
  CONTENTS = (FILES + ["manifest.json"]).sort.freeze

  def self.verify(dir = DIR)
    raise "Unexpected UI contents" unless Dir.children(dir).sort == CONTENTS
    CONTENTS.each do |name|
      raise "Expected a regular file: #{name}" unless File.lstat(File.join(dir, name)).file?
    end
    manifest = JSON.parse(File.read(File.join(dir, "manifest.json")))
    raise "Unexpected UI version" unless manifest["version"] == 2
    raise "Unexpected UI contents" unless manifest.fetch("files").keys.sort == FILES.sort
    FILES.each do |name|
      file = File.join(dir, name)
      raise "Invalid export: #{name}" unless Digest::SHA256.file(file).hexdigest == manifest["files"][name]
    end
  end

  def self.compare(dir)
    verify(dir)
    verify
    different = CONTENTS.reject { |file| FileUtils.compare_file(File.join(dir, file), File.join(DIR, file)) }
    raise "Rebuilt UI differs: #{different.join(", ")}" unless different.empty?
  end

  def self.import(dir)
    verify(dir)
    FileUtils.mkdir_p(DIR)
    CONTENTS.each { |name| FileUtils.cp(File.join(dir, name), DIR) }
  end
end

if $PROGRAM_NAME == __FILE__
  case ARGV.first
  when nil then UI.verify
  when "--compare" then UI.compare(ARGV.fetch(1))
  else UI.import(ARGV.fetch(0))
  end
end
