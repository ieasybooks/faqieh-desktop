require "minitest/autorun"
require "tmpdir"
require_relative "../packaging/ui"

class UITest < Minitest::Test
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
