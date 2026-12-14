require_relative "test_helper"
require_relative "../packaging/sign"

class UpdatesTest < DesktopTest
  class Trial < Faqieh::Updates
    attr_accessor :manifest, :package, :requests, :launched

    def fetch(uri, _limit)
      requests << uri
      yield(uri.path.end_with?(".json") ? manifest : package)
    end

    def launch(path, _entry)
      self.launched = File.binread(path)
    end
  end

  def setup
    super
    @key = OpenSSL::PKey.generate_key("ED25519")
    @online = true
    Faqieh::Release.files("0.0.2").each_value { |file| File.binwrite(File.join(@dir, file), file) }
    @manifest = Sign.envelope(@dir, "0.0.2", @key)
  end

  def trial(platform: "windows-x86_64", current: "0.0.1")
    Trial.new(@profile, online: -> { @online }, platform:, current:, key: OpenSSL::PKey.read(@key.public_to_pem)).tap do |updates|
      updates.requests = []
      updates.manifest = @manifest
      updates.package = Faqieh::Release.files("0.0.2").fetch(platform)
    end
  end

  def test_activation_requires_a_verified_installer_and_an_explicit_restart
    updates = trial
    @online = false
    updates.poll(manual: true)
    assert_empty updates.requests
    @online = true
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    assert_equal 2, updates.requests.size
    assert_nil updates.launched
    reopened = trial
    assert_equal :ready, reopened.state[:status]
    reopened.install
    assert_equal updates.package, reopened.launched
    reopened.install
    assert_equal :installing, reopened.state[:status]
    assert_equal :current, trial(current: "0.0.2").state[:status]
    assert_empty Dir[File.join(@dir, "updates", "*")]
  end

  def test_mismatched_signature_or_incomplete_file_does_not_replace_the_app
    updates = trial(platform: "macos-arm64")
    updates.manifest = Sign.envelope(@dir, "0.0.2", OpenSSL::PKey.generate_key("ED25519"))
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_equal 1, updates.requests.size
    updates.manifest = @manifest
    updates.package = "partial"
    updates.poll(manual: true).join
    assert_equal :error, updates.state[:status]
    assert_empty Dir[File.join(@dir, "updates", "*")]
    assert_nil updates.launched
  end

  def test_failed_refresh_preserves_the_previous_verified_package
    updates = trial
    updates.poll.join
    updates.manifest = "false"
    updates.poll(manual: true).join
    assert_equal 3, updates.requests.size
    assert_equal :ready, updates.state[:status]
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_rechecks_the_installer_after_downloading_and_before_restarting
    updates = trial
    updates.poll.join
    File.binwrite(File.join(@dir,"updates",updates.package), "x" * updates.package.bytesize)
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_nil updates.launched
    assert_equal :error, updates.state[:status]
  end

  def test_corrupt_pending_metadata_allows_startup_and_a_fresh_check
    updates = trial
    updates.poll.join
    File.write(File.join(@dir, "updates", "verified.json"), "null")
    reopened = trial
    assert_equal :error, reopened.state[:status]
    reopened.poll(manual: true).join
    assert_equal :ready, reopened.state[:status]
  end

  def test_daily_boundary_and_no_downgrade
    updates = trial(current:"0.0.10")
    updates.poll.join
    assert_equal :current, updates.state[:status]
    updates.poll
    assert_equal 1, updates.requests.size
    @profile.set("updates_at", Time.now.to_i - 86_400)
    updates.poll.join
    assert_equal 2, updates.requests.size
    updates.poll(manual:true).join
    assert_equal 3, updates.requests.size
    refute Faqieh::Release.newer?("0.0.1", "0.0.10")
    assert Faqieh::Release.newer?("0.0.10", "0.0.9")
  end
end
