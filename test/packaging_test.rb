require "minitest/autorun"
require "tmpdir"
require "json"
require_relative "../packaging/shell"

class PackagingTest < Minitest::Test
  def test_release_updates_keep_the_manifest_as_the_local_version
    override = ENV.delete("FAQIEH_VERSION")
    Dir.mktmpdir do |dir|
      config = File.join(dir, "release-please-config.json")
      FileUtils.cp(File.expand_path("../release-please-config.json", __dir__), config)
      initial = JSON.parse(File.read(config)).fetch("initial-version")
      source = File.read(File.expand_path("../werb.rb", __dir__))
      %w[0.0.0 0.0.1 0.0.2 0.0.3].each do |version|
        # Release Please's Ruby updater replaces a quoted version in its version file.
        source = source.sub(/(["'])\d+\.\d+\.\d+\1/, version.inspect)
        File.write(File.join(dir, "werb.rb"), source)
        File.write(File.join(dir, ".release-please-manifest.json"), JSON.generate("." => version))
        assert_equal(version == "0.0.0" ? initial : version, Werb::Config.load(dir).version)
      end
      ENV["FAQIEH_VERSION"] = "0.0.7"
      assert_equal "0.0.7", Werb::Config.load(dir).version
    end
  ensure
    ENV["FAQIEH_VERSION"] = override
  end
end
