require "minitest/autorun"
require "tmpdir"
require "json"
require_relative "../packaging/shell"

class PackagingTest < Minitest::Test
  def test_windows_shell_launches_the_requested_helper_in_the_app_language
    Dir.mktmpdir do |dir|
      source = File.join(Gem.loaded_specs.fetch("werb").full_gem_path, "shell", "desktop_windows.rb")
      FileUtils.cp(source, dir)
      Shell.windows_updates(dir)
      timer = File.read(File.join(dir, "desktop_windows.rb"))
      assert_includes timer, '    elsif a == 3'
      assert_includes timer, 'helper = "#{request}.#{values[4].to_i}.exe"'
      assert_match(/Process\.spawn\(helper, .*pid, values\[2\], values\[3\], chdir: folder/, timer)
    end
  end

  def test_werb_inherits_the_macos_response_policy_without_overriding_it
    Dir.mktmpdir do |dir|
      source = File.join(Gem.loaded_specs.fetch("werb").full_gem_path, "shell", "desktop_macos.rb")
      file = File.join(dir, "desktop_macos.rb")
      FileUtils.cp(source, file)
      Shell.configure_webview(dir, "macos-arm64")
      assert_includes File.read(file), 'objc_class("FaqiehNavigationDelegate")'
      File.write(file, File.read(source) + "\n# webView:decidePolicyForNavigationResponse:decisionHandler:")
      assert_match(/response policy/, assert_raises(RuntimeError) { Shell.configure_webview(dir, "macos-x86_64") }.message)
    end
  end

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
