require "minitest/autorun"
require "tmpdir"
require_relative "../packaging/ui"

class UITest < Minitest::Test
  def test_arabic_interface_loads_with_an_ascii_system_encoding
    script = <<~'RUBY'
      require_relative "lib/faqieh/app"
      view = Faqieh::View.new(nil, Struct.new(:language).new("ar"), false)
      page = Faqieh::View::PAGES.fetch("ar.html")
      abort unless page.encoding == Encoding::UTF_8 && page.valid_encoding?
      abort unless view.t(:downloads).match?(/\p{Arabic}/u)
    RUBY
    assert system(RbConfig.ruby, "-EUS-ASCII", "-rbundler/setup", "-e", script, chdir: File.expand_path("..", __dir__))
  end

  def test_compare_detects_a_valid_but_different_export
    Dir.mktmpdir do |dir|
      FileUtils.cp_r(UI::DIR, dir)
      copy = File.join(dir, "ui")
      UI.compare(copy)
      file = File.join(copy, "ar.html")
      File.write(file, File.read(file) + " ")
      path = File.join(copy, "manifest.json")
      manifest = JSON.parse(File.read(path))
      manifest.fetch("files")["ar.html"] = Digest::SHA256.file(file).hexdigest
      File.write(path, JSON.generate(manifest))
      error = assert_raises(RuntimeError) { UI.compare(copy) }
      assert_includes error.message, "ar.html"
    end
  end

  def test_build_rejects_unlisted_files_even_with_an_intact_manifest
    Dir.mktmpdir do |dir|
      FileUtils.cp_r(UI::DIR, dir)
      copy = File.join(dir, "ui")
      UI.verify(copy)
      File.write(File.join(copy, "stale.html"), "Left by a previous export")
      assert_raises(RuntimeError) { UI.verify(copy) }
    end
  end
end
