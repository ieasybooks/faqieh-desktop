require_relative "test_helper"
require_relative "../packaging/sign"

class UpdatesTest < DesktopTest
  class Trial < Faqieh::Updates
    attr_accessor :manifest, :package, :requests, :launched, :inspection, :revealed

    def check_installation = inspection || 0
    def reveal(path) = self.revealed = path

    def request_download(uri, _limit, _redirects, offset)
      requests << uri
      yield(uri.path.end_with?(".json") ? manifest : package.byteslice(offset..))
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

  def trial(platform: "windows-x86_64", current: "0.0.1", **options)
    Trial.new(@profile, online: -> { @online }, platform:, current:, key: OpenSSL::PKey.read(@key.public_to_pem), **options).tap do |updates|
      updates.requests = []
      updates.manifest = @manifest
      updates.package = Faqieh::Release.files("0.0.2").fetch(platform) unless platform == "apt"
    end
  end

  def test_new_windows_session_clears_only_abandoned_window_requests
    tmp = File.join(@dir, "tmp")
    Dir.mkdir(tmp)
    files = %w[update-123-456 update-123-456.part update-123-456.exe update-123-456.123.exe update-other started-123 update-123-456.txt update-other.exe]
    files.each { File.write(File.join(tmp, it), "unfinished") }
    trial
    assert_equal %w[started-123 update-123-456.txt update-other update-other.exe], Dir.children(tmp).sort
  end

  def test_a_new_window_leaves_the_previous_update_helper_alone
    root, pid, port = ENV.values_at("WERB_ROOT", "FAQIEH_WINDOW_PID", "WERB_PORT")
    ENV["WERB_ROOT"], ENV["FAQIEH_WINDOW_PID"], ENV["WERB_PORT"] = @dir, "123", "456"
    tmp = File.join(@dir, "tmp")
    runtime = File.join(@dir, "app", "runtime")
    FileUtils.mkdir_p([tmp, runtime])
    File.write(File.join(runtime, "FaqiehUpdate.exe"), "new")
    old = File.join(tmp, "update-123-456.999.exe")
    # A helper can still be displaying a notice even after PID and port reuse.
    # Keep the path occupied through real startup cleanup on every platform.
    Dir.mkdir(old)
    File.write(File.join(old, "locked"), "running")
    updates = trial
    marker = File.join(tmp, "update-123-456")
    entry = {"version" => "0.0.2", "sha256" => "digest"}
    Faqieh::Updates.instance_method(:launch).bind_call(updates, nil, entry)
    assert_equal "running", File.read(File.join(old, "locked"))
    request = File.read(marker)
    assert_match(/\A0\.0\.2\|digest\|#{Process.pid}\|ar\|\d+\z/, request)
    helper = "#{marker}.#{request.split("|").last}.exe"
    assert_equal "new", File.read(helper)
    @profile.set("language", "en")
    File.delete(marker)
    Faqieh::Updates.instance_method(:launch).bind_call(updates, nil, entry)
    assert_match(/\|en\|\d+\z/, File.read(marker))
    refute_equal request.split("|").last, File.read(marker).split("|").last
    assert_equal "new", File.read(helper)
  ensure
    ENV["WERB_ROOT"], ENV["FAQIEH_WINDOW_PID"], ENV["WERB_PORT"] = root, pid, port
  end

  def test_an_in_place_package_upgrade_requires_a_restart
    config = File.join(@dir, "desktop.conf")
    updates = Faqieh::Updates.new(@profile, online: -> { false }, platform: "apt", current: "0.0.1")
    File.write(config, "version=0.0.1\n")
    refute updates.restart?(@dir)
    File.write(config, "version=0.0.2\n")
    assert updates.restart?(@dir)
    refute trial.restart?(@dir)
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

  def test_restart_on_the_previous_version_reports_rollback_until_an_explicit_retry
    %w[windows-x86_64 macos-arm64].each do |platform|
      updates = trial(platform:)
      updates.poll(manual: true).join
      updates.install
      previous = trial(platform:)
      assert_equal :install_failed, previous.state[:status]
      previous.poll(manual: true).join
      assert_equal :install_failed, previous.state[:status]
      assert_nil previous.launched
      previous.install
      assert_equal updates.package, previous.launched
      assert_equal :current, trial(platform:, current: "0.0.2").state[:status]
      assert_nil @profile.get("install_target")
    end
  end

  def test_windows_checks_the_installation_before_requesting_a_restart_and_allows_local_retry
    updates = trial
    updates.poll.join
    @online = false
    [[7, :installation_files], [8, :inspection_failed], [9, :installation_backup], [1, :inspection_failed]].each do |code, reason|
      updates.inspection = code
      updates.install
      assert_equal reason, updates.state[:status]
      assert_equal "0.0.2", updates.state[:available]
      assert_nil updates.launched
      assert_nil @profile.get("install_target")
    end
    updates.inspection = 0
    updates.install
    assert_equal :installing, updates.state[:status]
    assert_equal updates.package, updates.launched
    assert_equal 2, updates.requests.size
  end

  def test_interactive_repair_reveals_only_the_verified_setup_offline
    updates = trial
    updates.poll.join
    assert_raises(Faqieh::Release::Invalid) { updates.show_installer }
    updates.inspection = 9
    updates.install
    @online = false
    updates.show_installer
    assert_equal File.join(@dir, "updates", updates.package), updates.revealed
    assert_nil updates.launched
    assert_equal 2, updates.requests.size
    File.write(updates.revealed, "changed")
    updates.revealed = nil
    assert_raises(Faqieh::Release::Invalid) { updates.show_installer }
    assert_nil updates.revealed
    assert_equal :error, updates.state[:status]
    assert_nil updates.state[:available]
    refute File.exist?(File.join(@dir, "updates", "verified.json"))
    refute File.exist?(File.join(@dir, "updates", updates.package))
    @online = true
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert_equal 4, updates.requests.size
  end

  def test_temporarily_unreadable_receipts_allow_offline_retry_without_skipping_verification
    updates = trial
    updates.poll.join
    @online = false
    updates.inspection = 9
    updates.install
    updates.define_singleton_method(:read_receipt) { raise Errno::EACCES }
    assert_raises(Faqieh::Release::Invalid) { updates.show_installer }
    assert_nil updates.revealed
    assert_equal :installation_backup, updates.state[:status]
    updates.singleton_class.remove_method(:read_receipt)
    updates.show_installer
    assert_equal File.join(@dir, "updates", updates.package), updates.revealed
    updates.inspection = 0
    updates.define_singleton_method(:read_receipt) { raise IOError }
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_nil updates.launched
    updates.singleton_class.remove_method(:read_receipt)
    updates.install
    assert_equal updates.package, updates.launched
    assert_equal 2, updates.requests.length
  end

  def test_startup_read_failure_offers_verification_again_while_offline
    updates = trial
    updates.poll.join
    locked = Class.new(Trial) do
      attr_reader :checks
      def verify_package(*)
        @checks = @checks.to_i + 1
        super
      end

      def read_receipt
        return super if @retried
        @retried = true
        raise Errno::EACCES
      end
    end
    reopened = locked.new(@profile, online: -> { false }, platform: "windows-x86_64", key: @key)
    assert_equal :verification_failed, reopened.state[:status]
    assert_nil reopened.launched
    reopened.install
    assert_equal updates.package, reopened.launched
    assert_equal 1, reopened.checks
    assert_equal :installing, reopened.state[:status]
    installed = locked.new(@profile, online: -> { false }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    assert_equal :verification_failed, installed.state[:status]
    installed.install
    assert_equal :current, installed.state[:status]
    assert_nil installed.launched
    assert_empty Dir.children(File.join(@dir, "updates"))
  end

  def test_manual_check_recovers_from_unreadable_update_files_without_losing_offline_retry
    updates = trial
    updates.poll.join
    locked = Class.new(Trial) do
      def read_receipt = raise(Errno::EACCES)
    end
    reopened = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", key: @key)
    reopened.requests = []
    reopened.manifest = "unavailable"
    assert_nil reopened.poll
    reopened.poll(manual: true).join
    assert_equal :verification_failed, reopened.state[:status]
    assert File.exist?(File.join(@dir, "updates", updates.package))
    reopened.manifest, reopened.package = @manifest, updates.package
    reopened.poll(manual: true).join
    assert_equal :ready, reopened.state[:status]
    # A fresh signed manifest can verify the existing file without fetching it again.
    assert_equal 2, reopened.requests.size
    assert reopened.requests.all? { |request| request.path.end_with?(".json") }
    assert_nil reopened.launched
  end

  def test_a_temporary_lock_on_the_installer_allows_verified_retry_offline
    updates = trial
    updates.poll.join
    @online = false
    updates.define_singleton_method(:verify_package) { |*| raise Errno::EACCES }
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_equal :ready, updates.state[:status]
    assert_nil updates.launched
    updates.singleton_class.remove_method(:verify_package)
    updates.install
    assert_equal updates.package, updates.launched
    assert_equal 2, updates.requests.size
  end

  def test_a_manual_retry_can_replace_an_unreadable_installer_named_by_the_current_receipt
    original = trial
    original.poll.join
    path = File.join(@dir, "updates", original.package)
    unreadable = File.stat(path).ino
    damaged = Class.new(Trial) do
      define_method(:verify_package) do |file, entry|
        raise Errno::EIO if File.stat(file).ino == unreadable
        super(file, entry)
      end
    end
    updates = offer(damaged.new(@profile, online: -> { true }, platform: "windows-x86_64", key: @key), "0.0.2")
    assert_equal :verification_failed, updates.state[:status]
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert updates.state[:preserved]
    assert_equal :ready, trial.state[:status]
    assert_empty Dir[path + ".unverified-*"]
    updates.install
    assert_equal original.package, updates.launched
  end

  def test_an_unreadable_installer_without_a_receipt_can_be_repaired
    updates = trial
    path = File.join(@dir, "updates", updates.package)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, updates.package)
    updates.define_singleton_method(:verify_package) do |file, entry|
      raise Errno::EACCES if file == path
      super(file, entry)
    end
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    assert_nil updates.state[:preserved]
    assert_empty Dir[path + ".unverified-*"]
    assert_equal :ready, trial.state[:status]
  end

  def test_a_fresh_download_preserves_unrecognized_bytes_at_the_new_installer_path
    original = trial
    original.poll.join
    updates = offer(trial, "0.0.3")
    file = File.join(@dir, "updates", updates.package)
    File.write(file, "keep")
    updates.poll(manual: true).join
    assert_equal ["keep"], Dir[file + ".unverified-*"].map { File.binread(it) }
    assert_equal File.dirname(file).tr("/", File::ALT_SEPARATOR || "/"), updates.state[:preserved]
    assert_equal updates.package, File.binread(file)
    assert_equal :ready, updates.state[:status]
    updates.install
    assert_equal updates.package, updates.launched
    refute File.exist?(File.join(@dir, "updates", original.package))
    FileUtils.mkdir_p(File.join(@dir, "tmp"))
    ENV["FAQIEH_UPDATE_START"] = SecureRandom.hex(16)
    replacement = trial(current: "0.0.3")
    replacement.confirm_start
    replacement.stop
    assert replacement.state[:preserved]
    reopened = trial(current: "0.0.3")
    assert reopened.state[:preserved]
    unknown = Dir[file + ".unverified-*"].fetch(0)
    assert_equal "keep", File.read(unknown)
    File.unlink(unknown)
    assert_nil reopened.state[:preserved]
  ensure
    ENV.delete("FAQIEH_UPDATE_START")
  end

  def test_a_scanner_blocking_rename_reuses_one_staged_package_only_after_reverification
    updates = trial
    path = File.join(@dir, "updates", updates.package)
    staged = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "keep")
    updates.define_singleton_method(:preserve_package) { |*, **| raise Errno::EACCES }
    [60, 120].each do |delay|
      updates.poll(manual: true).join
      assert_equal :error, updates.state[:status]
      assert_equal updates.package, File.binread(staged)
      assert_equal "keep", File.read(path)
      assert_equal 1, updates.requests.count { it.path.end_with?(".exe") }
      assert_in_delta Time.now.to_i + delay, updates.instance_variable_get(:@retry_at), 2
    end
    File.write(staged, "incomplete")
    updates.singleton_class.remove_method(:preserve_package)
    updates.poll(manual: true).join
    assert_equal 2, updates.requests.count { it.path.end_with?(".exe") }
    assert_equal :ready, updates.state[:status]
    refute File.exist?(staged)
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_a_scanner_holding_the_download_before_its_first_read_does_not_force_another_fetch
    updates = trial
    staged = File.join(@dir, "updates", "installer.part")
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == staged
      super(path, entry)
    end
    2.times do
      updates.poll(manual: true).join
      assert_equal :error, updates.state[:status]
      assert_equal updates.package, File.binread(staged)
      assert_nil updates.state[:available]
    end
    updates.singleton_class.remove_method(:verify_package)
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert_equal 1, updates.requests.count { it.path.end_with?(".exe") }
    refute File.exist?(staged)
  end

  def test_a_manual_install_retires_only_the_obsolete_staging_files
    updates = trial
    dir = File.join(@dir, "updates")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, updates.package), "keep")
    updates.define_singleton_method(:preserve_package) { |*, **| raise Errno::EACCES }
    updates.poll.join
    assert_equal updates.package, File.binread(File.join(dir, "installer.part"))
    File.write(File.join(dir, updates.package + ".part"), "old download")
    File.write(File.join(dir, "personal.part"), "personal")
    installed = trial(current: "0.0.2")
    installed.instance_variable_get(:@staging_cleanup).join
    installed.stop
    refute File.exist?(File.join(dir, "installer.part"))
    refute File.exist?(File.join(dir, updates.package + ".part"))
    assert_equal "personal", File.read(File.join(dir, "personal.part"))
    assert installed.state[:preserved]
    assert_equal ["keep"], Dir[File.join(dir, "*.kept")].map { File.read(it) }
  end

  def test_a_blocked_first_read_still_allows_manual_install_cleanup_after_restart
    updates = trial
    staged = File.join(@dir, "updates", "installer.part")
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == staged
      super(path, entry)
    end
    updates.poll.join
    assert_equal :error, updates.state[:status]
    reopened = trial
    assert_raises(Faqieh::Release::Invalid) { reopened.install }
    assert_equal updates.package, File.binread(staged)
    trial(current: "0.0.2").instance_variable_get(:@staging_cleanup).join
    refute File.exist?(staged)
  end

  def test_scanner_held_staging_keeps_the_cleanup_receipt_until_a_later_launch
    staged = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(staged))
    File.write(staged, trial.package)
    @profile.set("update_cleanup", @manifest)
    locked = Class.new(Trial) do
      def verify_package(*) = raise(Errno::EACCES)
    end
    installed = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    installed.instance_variable_get(:@staging_cleanup).join
    assert File.exist?(staged)
    assert @profile.get("update_cleanup")
    trial(current: "0.0.2").instance_variable_get(:@staging_cleanup).join
    refute File.exist?(staged)
    trial(current: "0.0.2")
    assert_nil @profile.get("update_cleanup")
  end

  def test_stop_during_staging_verification_leaves_cleanup_for_next_launch
    staged = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(staged))
    File.write(staged, trial.package)
    @profile.set("update_cleanup", @manifest)
    reading = Queue.new
    release = Queue.new
    slow = Class.new(Trial) do
      define_method(:verify_package) do |path, entry|
        reading << true
        release.pop(timeout: 5)
        super(path, entry)
      end
    end
    installed = slow.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    assert reading.pop(timeout: 3)
    installed.poll
    Timeout.timeout(2) { installed.stop }
    release << true
    installed.instance_variable_get(:@staging_cleanup).join
    assert File.exist?(staged)
    trial(current: "0.0.2").instance_variable_get(:@staging_cleanup).join
    refute File.exist?(staged)
  ensure
    release&.close
    installed&.instance_variable_get(:@staging_cleanup)&.join
  end

  def test_a_persistently_unreadable_staging_file_can_be_replaced
    updates = trial
    staged = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(staged))
    File.write(staged, "unreadable")
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EIO if path == staged && File.read(path) == "unreadable"
      super(path, entry)
    end
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_equal "unreadable", File.read(staged)
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert_equal 1, updates.requests.count { it.path.end_with?(".exe") }
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_short_sessions_can_recover_when_a_staging_file_cannot_be_read_or_removed
    dir = File.join(@dir, "updates")
    FileUtils.mkdir_p(dir)
    blocked = File.join(dir, "installer.part")
    File.write(blocked, "unreadable")
    open_app = lambda do
      updates = trial
      updates.define_singleton_method(:verify_package) do |path, entry|
        raise Errno::EIO if path == blocked
        super(path, entry)
      end
      updates.define_singleton_method(:remove_staging) do |path, identity|
        raise Errno::EACCES if path == blocked
        super(path, identity)
      end
      updates
    end
    6.times do
      updates = open_app.call
      updates.poll.join
      assert_equal :error, updates.state[:status]
      assert_equal 1, updates.requests.size
    end
    retrying = open_app.call
    retrying.poll.join
    assert_equal :ready, retrying.state[:status]
    assert_equal "unreadable", File.read(blocked)
    refute File.exist?(File.join(dir, "installer-retry.part"))
    assert_equal 7, JSON.parse(@profile.get("update_cleanup")).dig("unreadable", "installer.part", 1)
    retrying.install
    assert_equal retrying.package, retrying.launched
    next_release = offer(open_app.call, "0.0.3")
    @profile.set("updates_at", 0)
    next_release.poll.join
    assert_equal "0.0.3", next_release.state[:available]
    assert_equal "unreadable", File.read(blocked)
  end

  def test_a_locked_older_download_keeps_its_cleanup_record_when_the_other_name_is_published
    blocked = File.join(@dir, "updates", "installer.part")
    updates = trial
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == blocked
      super(path, entry)
    end
    updates.define_singleton_method(:remove_staging) do |path, identity|
      raise Errno::EACCES if path == blocked
      super(path, identity)
    end
    updates.poll.join
    previous = updates.package
    assert_equal previous, File.binread(blocked)
    offer(updates, "0.0.3")
    2.times { updates.poll(manual: true).join }
    assert_equal :ready, updates.state[:status]
    assert_equal "0.0.3", updates.state[:available]
    assert_equal previous, File.binread(blocked)
    assert_includes JSON.parse(@profile.get("update_cleanup")).fetch("installers"), @manifest
    locked = Class.new(Trial) do
      define_method(:verify_package) do |path, entry|
        raise Errno::EACCES if path == blocked
        super(path, entry)
      end
    end
    scanner = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.3", key: @key)
    scanner.instance_variable_get(:@staging_cleanup).join
    assert_equal [@manifest], JSON.parse(@profile.get("update_cleanup")).fetch("installers")
    installed = trial(current: "0.0.3")
    installed.instance_variable_get(:@staging_cleanup).join
    refute File.exist?(blocked)
    trial(current: "0.0.3")
    assert_nil @profile.get("update_cleanup")
  end

  def test_a_new_staging_file_does_not_inherit_the_previous_read_failure
    file = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(file))
    %w[first replacement].each do |content|
      File.write(file, content)
      updates = trial
      updates.define_singleton_method(:verify_package) { |*| raise Errno::EIO }
      updates.poll(manual: true).join
      assert_equal :error, updates.state[:status]
      assert_equal content, File.read(file)
      assert_equal 1, updates.requests.size
    end
  end

  def test_manual_install_cleanup_does_not_hold_up_startup_or_race_a_following_download
    dir = File.join(@dir, "updates")
    FileUtils.mkdir_p(dir)
    staged = File.join(dir, "installer.part")
    File.write(staged, trial.package)
    @profile.set("update_cleanup", @manifest)
    verifying = Queue.new
    release = Queue.new
    slow = Class.new(Trial) do
      define_method(:verify_package) do |path, entry|
        if path == staged && entry["version"] == "0.0.2"
          verifying << true
          release.pop(timeout: 5)
        end
        super(path, entry)
      end
    end
    installed = slow.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    assert verifying.pop(timeout: 3)
    assert_equal :current, installed.state[:status]
    assert File.exist?(staged)
    offer(installed, "0.0.3")
    check = installed.poll(manual: true)
    assert_equal :checking, installed.state[:status]
    release << true
    check.join
    assert_equal :ready, installed.state[:status]
    refute File.exist?(staged)
    installed.install
    assert_equal installed.package, installed.launched
  ensure
    release&.close
    installed&.stop
  end

  def test_a_blocked_fallback_download_survives_restart_and_is_verified_before_reuse
    updates = trial
    dir = File.join(@dir, "updates")
    blocker = File.join(dir, "installer.part")
    FileUtils.mkdir_p(blocker)
    File.write(File.join(dir, updates.package), "keep")
    updates.define_singleton_method(:preserve_package) { |*, **| raise Errno::EACCES }
    updates.poll.join
    assert_equal :error, updates.state[:status]
    staged = File.join(dir, "installer-retry.part")
    assert_equal updates.package, File.binread(staged)
    Dir.rmdir(blocker)
    reopened = trial
    assert_raises(Faqieh::Release::Invalid) { reopened.install }
    reopened.poll(manual: true).join
    assert_equal :ready, reopened.state[:status]
    assert_equal 0, reopened.requests.count { it.path.end_with?(".exe") }
    assert_equal ["keep"], Dir[File.join(dir, "*.kept")].map { File.read(it) }
    refute File.exist?(staged)
    reopened.install
    assert_equal updates.package, reopened.launched
  end

  def test_a_directory_at_the_staging_name_does_not_block_a_verified_download
    updates = trial
    path = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "personal"), "keep")
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    assert_equal "keep", File.read(File.join(path, "personal"))
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_a_duplicate_locked_across_cleanup_does_not_block_retiring_the_main_package
    updates = trial
    updates.poll.join
    path = File.join(@dir, "updates", updates.package)
    copy = path + ".unverified-" + SecureRandom.hex(12)
    FileUtils.cp(path, copy)
    locked = Class.new(Trial) do
      define_method(:verify_package) do |file, entry|
        raise Errno::EACCES if file == copy
        super(file, entry)
      end
    end
    replacement = locked.new(@profile, online: -> { false }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    assert replacement.state[:preserved]
    assert File.exist?(copy)
    refute File.exist?(path)
    assert_nil trial(current: "0.0.2").state[:preserved]
    refute File.exist?(copy)
  end

  def test_a_non_file_installer_does_not_lose_a_locked_duplicates_cleanup_record
    updates = trial
    updates.poll.join
    path = File.join(@dir, "updates", updates.package)
    copy = path + ".unverified-" + SecureRandom.hex(12)
    File.rename(path, copy)
    Dir.mkdir(path)
    locked = Class.new(Trial) do
      define_method(:verify_package) do |file, entry|
        raise Errno::EACCES if file == copy
        super(file, entry)
      end
    end
    replacement = locked.new(@profile, online: -> { false }, platform: "windows-x86_64", current: "0.0.2", key: @key)
    assert replacement.state[:preserved]
    assert File.exist?(copy)
    assert_nil trial(current: "0.0.2").state[:preserved]
    refute File.exist?(copy)
    assert File.directory?(path)
  end

  def test_a_metered_connection_requires_a_manual_check_and_low_space_prevents_a_download
    updates = trial(metered: -> { true })
    assert_nil updates.poll
    assert_equal :deferred, updates.state[:status]
    assert_empty updates.requests
    updates.define_singleton_method(:available_space) { Faqieh::DownloadSpace::HEADROOM }
    updates.poll(manual: true).join
    assert_equal :space, updates.state[:status]
    assert_equal 1, updates.requests.size
    assert_empty Dir.children(File.join(@dir, "updates"))
    updates.singleton_class.remove_method(:available_space)
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
  end

  def test_unknown_free_space_holds_a_real_reserve_until_the_download_finishes
    updates = trial
    dir = File.join(@dir, "updates")
    reserve = reserved = visible = nil
    updates.define_singleton_method(:available_space) { raise Faqieh::Device::SpaceUnavailable }
    updates.define_singleton_method(:with_headroom) do |bytes, &transfer|
      super(bytes) do |file|
        reserve = file
        transfer.call
      end
    end
    updates.define_singleton_method(:fetch) do |uri, limit, **options, &write|
      if uri.path.end_with?(".exe")
        reserved = reserve.stat.size
        visible = Dir[File.join(dir, "headroom*")]
      end
      super(uri, limit, **options, &write)
    end
    updates.poll.join
    assert_equal Faqieh::DownloadSpace::HEADROOM, reserved
    assert_empty visible
    assert reserve.closed?
    assert_empty Dir[File.join(dir, "headroom*")]
    assert_equal :ready, updates.state[:status]
  end

  def test_a_manual_check_interrupted_offline_retries_on_reconnect_even_after_a_recent_success
    updates = trial
    @profile.set("updates_at", Time.now.to_i)
    updates.define_singleton_method(:fetch) { |*| raise Faqieh::Updates::Interrupted }
    updates.poll(manual: true).join
    assert_equal :interrupted, updates.state[:status]
    @online = false
    assert_nil updates.poll
    updates.singleton_class.remove_method(:fetch)
    @online = true
    updates.poll.join
    assert_equal :ready, updates.state[:status]
  end

  Response = Data.define(:code, :range, :chunks) do
    def [](key) = (range if key == "Content-Range")
    def read_body(&block) = chunks.each(&block)
  end

  def interrupt_download(error = Net::ReadTimeout)
    updates = trial
    updates.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
      if uri.path.end_with?(".exe")
        write.call(package.byteslice(0, 5))
        raise error
      end
      super(uri, limit, offset:, &write)
    end
    updates.poll.join
    assert_equal error == Faqieh::Updates::Metered ? :deferred : :error, updates.state[:status]
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    staged = File.join(@dir, "updates", "installer.part")
    assert_equal updates.package.byteslice(0, 5), File.binread(staged)
    staged
  end

  def test_windows_staging_uses_the_path_device_and_the_open_handle_inode
    updates = trial
    dir = File.join(@dir, "updates")
    FileUtils.mkdir_p(dir)
    device = File.stat(dir).dev
    handle = Data.define(:dev, :ino).new(device + 1, 42)
    assert_equal [device, 42], updates.send(:staging_handle_id, handle, windows: true)
    assert_equal [device + 1, 42], updates.send(:staging_handle_id, handle, windows: false)
  end

  def test_a_metered_interruption_resumes_only_the_missing_bytes_after_restart
    staged = interrupt_download(Faqieh::Updates::Metered)
    restored = trial
    offsets = []
    restored.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    restored.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
      if uri.path.end_with?(".exe")
        offsets << offset
        read_download(Response.new("206", "bytes 5-#{limit - 1}/#{limit}", [package.byteslice(5..)]), limit, offset, &write)
      else
        super(uri, limit, offset:, &write)
      end
    end
    restored.poll.join
    assert_equal [5], offsets
    assert_equal :ready, restored.state[:status]
    refute File.exist?(staged)
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_an_abrupt_exit_leaves_a_resumable_download_before_the_interrupt_handler_runs
    updates = trial
    profile = @profile
    in_progress = nil
    updates.define_singleton_method(:request_download) do |uri, limit, redirects, offset, &write|
      if uri.path.end_with?(".exe")
        write.call(package.byteslice(0, 5))
        in_progress = profile.get("update_cleanup")
        raise Net::ReadTimeout
      end
      super(uri, limit, redirects, offset, &write)
    end
    updates.poll.join
    # Restore exactly what survived on disk before the rescue ran.
    refute_nil in_progress
    @profile.set("update_cleanup", in_progress)
    restored = trial
    assert_raises(Faqieh::Release::Invalid) { restored.install }
    restored.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    restored.poll.join
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_a_changed_in_progress_prefix_cannot_be_published_after_an_abrupt_exit
    updates = trial
    profile = @profile
    in_progress = nil
    updates.define_singleton_method(:transfer_installer) do |output, entry, manual|
      output.write("wrong")
      in_progress = profile.get("update_cleanup")
      raise Net::ReadTimeout
    end
    updates.poll.join
    @profile.set("update_cleanup", in_progress)
    restored = trial
    restored.poll.join
    assert_equal :error, restored.state[:status]
    refute File.exist?(File.join(@dir, "updates", "verified.json"))
    assert_raises(Faqieh::Release::Invalid) { restored.install }
    restored.poll(manual: true).join
    assert_equal :ready, restored.state[:status]
  end

  def test_an_ignored_range_restarts_only_once_and_still_verifies_the_result
    interrupt_download
    restored = trial
    offsets = []
    restored.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
      if uri.path.end_with?(".exe")
        offsets << offset
        read_download(Response.new("200", nil, [package.byteslice(0, 3), package.byteslice(3..)]), limit, offset, &write)
      else
        super(uri, limit, offset:, &write)
      end
    end
    restored.poll.join
    assert_equal [5], offsets
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_tls_truncation_and_transient_http_failures_keep_the_prefix_through_restart
    staged = interrupt_download(OpenSSL::SSL::SSLError)
    offsets = []
    %w[404 429 503].each do |code|
      restored = trial
      restored.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
        if uri.path.end_with?(".exe")
          offsets << offset
          read_download(Response.new(code, nil, ["temporary error"]), limit, offset, &write)
        else
          super(uri, limit, offset:, &write)
        end
      end
      restored.poll.join
      assert_equal :error, restored.state[:status]
      assert_equal restored.package.byteslice(0, 5), File.binread(staged)
      assert_nil restored.poll
    end
    assert_equal [5, 5, 5], offsets
    retried = trial
    retried.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    retried.poll.join
    retried.install
    assert_equal retried.package, retried.launched
  end

  def test_a_temporary_scanner_lock_on_reopen_keeps_the_partial_for_a_later_check
    staged = interrupt_download
    locked = trial
    locked.define_singleton_method(:staging_handle_id) { |*| raise Errno::EACCES }
    locked.poll.join
    assert_equal :error, locked.state[:status]
    assert_equal locked.package.byteslice(0, 5), File.binread(staged)
    assert_equal 1, locked.requests.size
    retried = trial
    retried.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    retried.poll.join
    retried.install
    assert_equal retried.package, retried.launched
  end

  def test_repeated_capacity_errors_on_reopen_do_not_mark_a_partial_for_replacement
    staged = interrupt_download
    updates = trial
    updates.define_singleton_method(:staging_handle_id) { |*| raise Errno::ENOSPC }
    2.times do
      updates.poll(manual: true).join
      assert_equal :space, updates.state[:status]
      assert_equal updates.package.byteslice(0, 5), File.binread(staged)
      assert_in_delta Time.now.to_i + 3600, updates.instance_variable_get(:@retry_at), 2
    end
    restored = trial
    restored.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    restored.poll(manual: true).join
    assert_equal :ready, restored.state[:status]
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_a_scanner_blocking_inspection_on_close_keeps_the_prefix_for_a_same_session_retry
    staged = File.join(@dir, "updates", "installer.part")
    updates = trial
    offsets = []
    blocked = false
    updates.define_singleton_method(:request_download) do |uri, limit, redirects, offset, &write|
      if uri.path.end_with?(".exe")
        offsets << offset
        if offsets.size < 3
          write.call(package.byteslice(offset, 5))
          blocked = true
          raise Net::ReadTimeout
        end
      end
      super(uri, limit, redirects, offset, &write)
    end
    updates.define_singleton_method(:installer_identity) do |path|
      if path == staged && blocked
        blocked = false
        raise Errno::EACCES
      end
      super(path)
    end
    [5, 10].each do |length|
      updates.poll(manual: true).join
      assert_equal updates.package.byteslice(0, length), File.binread(staged)
    end
    updates.poll(manual: true).join
    assert_equal [0, 5, 10], offsets
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_a_partial_that_stays_locked_through_a_fallback_is_retired_after_install
    staged = interrupt_download
    locked = trial
    locked.define_singleton_method(:staging_handle_id) { |*| raise Errno::EACCES }
    2.times { locked.poll(manual: true).join }
    locked.singleton_class.remove_method(:staging_handle_id)
    locked.define_singleton_method(:remove_staging) { |*| raise Errno::EACCES }
    locked.poll(manual: true).join
    assert_equal :ready, locked.state[:status]
    assert_equal 5, File.size(staged)
    installed = trial(current: "0.0.2")
    installed.instance_variable_get(:@staging_cleanup).join
    refute File.exist?(staged)
  end

  def test_a_receipt_for_an_unreadable_package_does_not_discard_an_interrupted_repair
    trial.poll.join
    locked = Class.new(Trial) do
      def verify_package(path, entry)
        raise Errno::EACCES if path.end_with?(".exe")
        super
      end
    end
    reopen = lambda do
      updates = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.1", key: @key)
      offer(updates, "0.0.2")
    end
    first = reopen.call
    assert_equal :verification_failed, first.state[:status]
    first.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
      if uri.path.end_with?(".exe")
        write.call(package.byteslice(0, 5))
        raise Net::ReadTimeout
      end
      super(uri, limit, offset:, &write)
    end
    first.poll(manual: true).join
    restored = reopen.call
    restored.define_singleton_method(:available_space) { package.bytesize - 5 + Faqieh::DownloadSpace::HEADROOM }
    restored.poll(manual: true).join
    assert_equal :ready, restored.state[:status]
    verified = trial
    verified.install
    assert_equal restored.package, verified.launched
  end

  def test_reusing_a_readable_installer_retires_the_interrupted_repair
    original = trial
    original.poll.join
    package = File.join(@dir, "updates", original.package)
    staged = File.join(@dir, "updates", "installer.part")
    [false, true].each do |restart|
      locked = true
      repair = Class.new(Trial) do
        define_method(:verify_package) do |path, entry|
          raise Errno::EACCES if locked && path == package
          super(path, entry)
        end
        def transfer_installer(output, *)
          output.write(package.byteslice(0, 5))
          raise Net::ReadTimeout
        end
      end
      app = repair.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.1", key: @key)
      offer(app, "0.0.2").poll(manual: true).join
      assert_equal 5, File.size(staged)
      locked = false
      if restart
        app = trial
      else
        app.poll(manual: true).join
      end
      assert_equal :ready, app.state[:status]
      refute File.exist?(staged)
      assert_empty JSON.parse(@profile.get("update_cleanup")).fetch("parts")
      assert_equal original.package, File.binread(app.send(:verified_package))
    end
  end

  def test_a_malformed_range_or_oversized_remainder_is_rejected
    updates = trial
    ["bytes 1-7/8", "bytes 2-6/8", "bytes 2-7/9", nil].each do |range|
      assert_raises(Faqieh::Release::Invalid) do
        updates.send(:read_download, Response.new("206", range, ["123456"]), 8, 2) { flunk }
      end
    end
    assert_raises(Faqieh::Release::Invalid) do
      updates.send(:read_download, Response.new("206", "bytes 2-7/8", ["1234567"]), 8, 2) { flunk }
    end
  end

  def test_an_interrupted_download_is_not_appended_to_a_replaced_file
    staged = interrupt_download
    File.write(staged, "replacement")
    restored = trial
    restored.poll.join
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_a_second_link_to_a_partial_needs_no_scanner_retries
    staged = interrupt_download
    other = File.join(@dir, "other")
    File.link(staged, other)
    restored = trial
    restored.poll.join
    assert_equal :ready, restored.state[:status]
    assert_equal restored.package.byteslice(0, 5), File.binread(other)
  end

  def test_a_bad_remainder_cannot_publish_a_receipt_and_the_next_check_starts_over
    staged = interrupt_download
    restored = trial
    restored.package = "x" * restored.package.bytesize
    restored.poll.join
    assert_equal :error, restored.state[:status]
    assert_raises(Faqieh::Release::Invalid) { restored.install }
    refute File.exist?(staged)
    refute File.exist?(File.join(@dir, "updates", "verified.json"))
    retried = trial
    retried.poll.join
    retried.install
    assert_equal retried.package, retried.launched
  end

  def test_a_different_manifest_restarts_the_interrupted_download
    interrupt_download
    restored = offer(trial, "0.0.3")
    offsets = []
    restored.define_singleton_method(:fetch) do |uri, limit, offset: 0, &write|
      offsets << offset if uri.path.end_with?(".exe")
      super(uri, limit, offset:, &write)
    end
    restored.poll.join
    assert_equal [0], offsets
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_a_withdrawn_partial_is_retired_without_a_request_for_more_bytes
    staged = interrupt_download
    restored = offer(trial, "0.0.1")
    restored.poll.join
    assert_equal 1, restored.requests.length
    refute File.exist?(staged)
    assert_nil @profile.get("update_cleanup")
  end

  def test_a_socket_timeout_while_offline_retries_on_the_next_connection
    updates = trial
    @profile.set("updates_at", Time.now.to_i)
    disconnect = -> { @online = false }
    updates.define_singleton_method(:fetch) do |*|
      disconnect.call
      raise Net::ReadTimeout
    end
    updates.poll(manual: true).join
    assert_equal :interrupted, updates.state[:status]
    assert_nil updates.poll
    updates.singleton_class.remove_method(:fetch)
    @online = true
    updates.poll(reconnected: true).join
    assert_equal :ready, updates.state[:status]
  end

  def test_a_certificate_verification_failure_keeps_the_hourly_retry_and_the_partial
    staged = interrupt_download
    app = trial
    app.define_singleton_method(:request_download) do |uri, *args, &write|
      raise OpenSSL::SSL::SSLError, "SSL_connect: certificate verify failed (certificate has expired)" if uri.path.end_with?(".exe")
      super(uri, *args, &write)
    end
    app.poll.join
    assert_equal :error, app.state[:status]
    assert_in_delta Time.now.to_i + 3600, app.instance_variable_get(:@retry_at), 2
    assert_nil app.poll(reconnected: true)
    assert_equal 5, File.size(staged)
  end

  def test_socket_failures_between_probes_back_off_without_losing_the_partial
    staged = interrupt_download
    updates = trial
    offsets = []
    updates.define_singleton_method(:request_download) do |uri, limit, redirects, offset, &write|
      if uri.path.end_with?(".exe")
        offsets << offset
        raise(offsets.length == 1 ? Errno::EADDRNOTAVAIL : Errno::EACCES)
      end
      super(uri, limit, redirects, offset, &write)
    end
    [60, 120].each do |delay|
      updates.poll(manual: true).join
      assert_in_delta Time.now.to_i + delay, updates.instance_variable_get(:@retry_at), 2
      assert_nil updates.poll
      assert_equal 5, File.size(staged)
    end
    assert_equal [5, 5], offsets
    updates.singleton_class.remove_method(:request_download)
    updates.poll(reconnected: true).join
    assert_equal :ready, updates.state[:status]
  end

  def test_a_disk_error_in_the_response_consumer_is_not_a_socket_failure
    updates = trial
    assert_raises(Errno::ENOSPC) do
      updates.send(:fetch, URI("https://github.com/installer.exe"), 1024) { raise Errno::ENOSPC }
    end
  end

  def test_a_reset_waits_for_reconnect_even_if_it_arrives_during_the_failed_check
    updates = trial
    updates.define_singleton_method(:request_download) { |*| raise Errno::ECONNRESET }
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_nil updates.poll
    started, release = Queue.new, Queue.new
    updates.define_singleton_method(:request_download) do |*|
      started << true
      release.pop(timeout: 5)
      raise Net::ReadTimeout
    end
    worker = updates.poll(manual: true)
    assert started.pop(timeout: 3)
    assert_nil updates.poll(reconnected: true)
    release << true
    worker.join
    updates.singleton_class.remove_method(:request_download)
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    assert_nil updates.poll
  ensure
    release&.close
    worker&.join
  end

  def test_an_automatic_download_paused_by_metering_is_not_reported_as_current
    metered = false
    updates = trial(metered: -> { metered })
    updates.define_singleton_method(:fetch) do |uri, limit, **options, &write|
      metered = true if uri.path.end_with?(".exe")
      super(uri, limit, **options, &write)
    end
    updates.poll.join
    assert_equal :deferred, updates.state[:status]
    assert_nil @profile.get("updates_at")
    assert_empty Dir.children(File.join(@dir, "updates"))
    metered = false
    updates.singleton_class.remove_method(:fetch)
    updates.poll.join
    assert_equal :ready, updates.state[:status]
  end

  def test_metered_does_not_disable_the_local_apt_check
    updates = trial(platform: "apt", metered: -> { true })
    updates.define_singleton_method(:check) { |*| @status = :apt }
    updates.poll.join
    assert_equal :apt, updates.state[:status]
  end

  def test_a_partial_installer_without_a_receipt_can_be_repaired_once
    updates = trial
    updates.poll.join
    folder = File.join(@dir, "updates")
    file = File.join(folder, updates.package)
    File.unlink(File.join(folder, "verified.json"))
    File.write(file, "interrupted")
    reopened = trial
    reopened.poll(manual: true).join
    reopened.poll(manual: true).join
    assert_equal 1, reopened.requests.count { |request| request.path.end_with?(".exe") }
    assert_equal ["interrupted"], Dir[file + ".unverified-*"].map { File.binread(it) }
    @online = false
    repaired = trial
    repaired.install
    assert_equal updates.package, repaired.launched
  end

  def test_a_failed_download_does_not_move_a_conflicting_file
    updates = trial
    file = File.join(@dir, "updates", updates.package)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "keep")
    updates.package = "invalid"
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_equal "keep", File.read(file)
    assert_empty Dir[file + ".unverified-*"]
  end

  def test_a_conflicting_link_stops_the_check_before_downloading
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    updates = trial
    file = File.join(@dir, "updates", updates.package)
    FileUtils.mkdir_p(File.dirname(file))
    File.symlink(file + ".missing", file)
    updates.poll.join
    assert_equal 1, updates.requests.length
    assert_equal :error, updates.state[:status]
    assert File.symlink?(file)
  end

  def test_a_file_appearing_during_a_download_is_left_alone
    updates = trial
    file = File.join(@dir, "updates", updates.package)
    updates.define_singleton_method(:fetch) do |uri, limit, **options, &write|
      File.write(file, "keep") if uri.path.end_with?(".exe")
      super(uri, limit, **options, &write)
    end
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_equal "keep", File.read(file)
    assert_nil updates.state[:available]
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert_equal 1, updates.requests.count { it.path.end_with?(".exe") }
    assert_equal ["keep"], Dir[file + ".unverified-*.kept"].map { File.read(it) }
  end

  def offer(updates, version)
    files = Faqieh::Release.files(version)
    files.each_value { |file| File.binwrite(File.join(@dir, file), file) }
    updates.manifest = Sign.envelope(@dir, version, @key)
    updates.package = files.fetch("windows-x86_64")
    updates.requests = []
    updates
  end

  def locked_receipt
    locked = Class.new(Trial) do
      def read_receipt = raise(Errno::EACCES)
    end
    locked.new(@profile, online: -> { true }, platform: "windows-x86_64", key: @key)
  end

  def test_online_recovery_removes_only_the_previously_verified_installer
    previous = trial
    previous.poll.join
    folder = File.join(@dir, "updates")
    personal = File.join(folder, "personal.exe")
    File.write(personal, "keep")
    updates = offer(locked_receipt, "0.0.3")
    assert_equal :verification_failed, updates.state[:status]
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    refute File.exist?(File.join(folder, previous.package))
    assert_equal updates.package, File.binread(File.join(folder, updates.package))
    assert_equal "keep", File.read(personal)
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_nil updates.launched
  end

  def test_a_superseded_installer_with_different_contents_is_kept_and_reported
    updates = trial
    updates.poll.join
    file = File.join(@dir, "updates", updates.package)
    File.write(file, "keep")
    newer = offer(locked_receipt, "0.0.3")
    newer.poll(manual: true).join
    assert newer.state[:preserved]
    refute File.exist?(file)
    assert_equal ["keep"], Dir[file + ".unverified-*.kept"].map { File.read(it) }
    File.write(file, updates.package)
    @profile.set("update_cleanup", "{}")
    offer(locked_receipt, "0.0.4").poll(manual: true).join
    assert_equal updates.package, File.read(file)
  end

  def test_a_cleanup_receipt_never_follows_a_replaced_installer_link
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    updates = trial
    updates.poll.join
    file = File.join(@dir, "updates", updates.package)
    File.unlink(file)
    File.symlink(File.join(@dir, updates.package), file)
    offer(locked_receipt, "0.0.3").poll(manual: true).join
    assert File.symlink?(file)
    assert_equal updates.package, File.binread(file)
  end

  def test_receipt_replacement_failure_reuses_verified_bytes_and_keeps_the_previous_offline_retry
    previous = trial
    previous.poll.join
    folder = File.join(@dir, "updates")
    updates = offer(locked_receipt, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll(manual: true).join
    assert_equal :verification_failed, updates.state[:status]
    assert_equal [previous.package, updates.package, "verified.json"].sort, Dir.children(folder).sort
    updates.poll(manual: true).join
    assert_equal 1, updates.requests.count { it.path.end_with?(".exe") }
    assert_equal previous.manifest, File.binread(File.join(folder, "verified.json"))
    @online = false
    restored = trial
    restored.install
    assert_equal previous.package, restored.launched
    assert_equal updates.package, File.binread(File.join(folder, updates.package))
    @online = true
    retried = offer(trial, "0.0.3")
    retried.poll(manual: true).join
    assert_equal :ready, retried.state[:status]
    assert_equal 0, retried.requests.count { it.path.end_with?(".exe") }
    retried.install
    assert_equal updates.package, retried.launched
  end

  def test_a_withdrawn_release_retires_only_the_unpublished_package
    previous = trial
    previous.poll.join
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll(manual: true).join
    path = File.join(@dir, "updates", updates.package)
    assert File.exist?(path)
    restored = offer(trial, "0.0.1")
    restored.poll(manual: true).join
    refute File.exist?(path)
    assert_equal 1, restored.requests.length
    assert_nil JSON.parse(@profile.get("update_cleanup"))["staged"]
    @online = false
    restored.install
    assert_equal previous.package, restored.launched
  end

  def test_a_withdrawn_package_is_reclaimed_before_budgeting_its_replacement
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll.join
    withdrawn = File.join(@dir, "updates", updates.package)
    assert File.exist?(withdrawn)
    restored = trial
    restored.define_singleton_method(:available_space) do
      Faqieh::DownloadSpace::HEADROOM + (File.exist?(withdrawn) ? 0 : package.bytesize)
    end
    restored.poll.join
    refute File.exist?(withdrawn)
    assert_equal :ready, restored.state[:status]
    restored.install
    assert_equal restored.package, restored.launched
  end

  def test_withdrawal_retries_a_locked_final_package_before_budgeting_the_next_attempt
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll.join
    withdrawn = File.join(@dir, "updates", updates.package)
    restored = trial
    restored.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == withdrawn
      super(path, entry)
    end
    restored.define_singleton_method(:available_space) do
      Faqieh::DownloadSpace::HEADROOM + (File.exist?(withdrawn) ? 0 : package.bytesize)
    end
    restored.poll.join
    assert_equal :space, restored.state[:status]
    assert_in_delta Time.now.to_i + 60, restored.instance_variable_get(:@retry_at), 2
    assert File.exist?(withdrawn)
    restored.singleton_class.remove_method(:verify_package)
    restored.poll(manual: true).join
    refute File.exist?(withdrawn)
    assert_equal :ready, restored.state[:status]
  end

  def test_a_missing_receipt_during_manual_repair_allows_a_withdrawn_package_to_be_retired
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll.join
    withdrawn = File.join(@dir, "updates", updates.package)
    restored = offer(locked_receipt, "0.0.2")
    assert_equal :verification_failed, restored.state[:status]
    assert File.exist?(withdrawn)
    restored.define_singleton_method(:read_receipt) { raise Errno::ENOENT }
    restored.define_singleton_method(:available_space) do
      Faqieh::DownloadSpace::HEADROOM + (File.exist?(withdrawn) ? 0 : package.bytesize)
    end
    restored.poll(manual: true).join
    refute File.exist?(withdrawn)
    assert_equal :ready, restored.state[:status]
    assert_equal :ready, trial.state[:status]
  end

  def test_a_signed_receipt_protects_its_unreadable_package_during_withdrawal_and_repair
    updates = trial
    updates.poll.join
    current = File.join(@dir, "updates", updates.package)
    offer(updates, "0.0.3")
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll(manual: true).join
    withdrawn = File.join(@dir, "updates", updates.package)
    locked = Class.new(Trial) do
      define_method(:verify_package) do |path, entry|
        raise Errno::EACCES if path == current
        super(path, entry)
      end
      define_method(:available_space) do
        Faqieh::DownloadSpace::HEADROOM + (File.exist?(withdrawn) ? 0 : package.bytesize)
      end
    end
    restored = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", current: "0.0.1", key: @key)
    assert_equal :verification_failed, restored.state[:status]
    assert File.exist?(withdrawn)
    offer(restored, "0.0.2").poll(manual: true).join
    refute File.exist?(withdrawn)
    assert_equal :ready, restored.state[:status]
    verified = trial
    verified.install
    assert_equal restored.package, verified.launched
  end

  def test_a_withdrawn_staging_file_is_retired_after_a_locked_fallback_publication
    blocked = File.join(@dir, "updates", "installer.part")
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == blocked
      super(path, entry)
    end
    updates.define_singleton_method(:remove_staging) { |*| raise Errno::EACCES }
    updates.poll.join
    assert_equal updates.package, File.binread(blocked)
    offer(updates, "0.0.2")
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
    assert File.exist?(blocked)
    reopened = trial(current: "0.0.2")
    reopened.instance_variable_get(:@staging_cleanup)&.join
    refute File.exist?(blocked)
  end

  def test_legacy_staging_with_two_releases_retires_only_the_obsolete_installer
    older = trial
    newer = offer(trial, "0.0.3")
    dir = File.join(@dir, "updates")
    FileUtils.mkdir_p(dir)
    first, second = Faqieh::Updates::STAGING_NAMES.map { |name| File.join(dir, name) }
    File.binwrite(first, older.package)
    File.binwrite(second, newer.package)
    @profile.set("update_cleanup", JSON.generate(installers: [older.manifest, newer.manifest], staged: newer.package, partial: nil))
    app = trial(current: "0.0.2")
    app.instance_variable_get(:@staging_cleanup)&.join
    refute File.exist?(first)
    assert_equal newer.package, File.binread(second)
    offer(app, "0.0.3").poll.join
    assert_equal 1, app.requests.length
    assert_equal :ready, app.state[:status]
  end

  def test_a_legacy_completed_download_survives_a_scanner_lock_and_fallback
    blocked = File.join(@dir, "updates", "installer.part")
    FileUtils.mkdir_p(File.dirname(blocked))
    package = trial.package
    File.binwrite(blocked, package)
    @profile.set("update_cleanup", JSON.generate(installers: [@manifest], staged: package, partial: nil))
    updates = offer(trial, "0.0.3")
    updates.define_singleton_method(:verify_package) do |path, entry|
      raise Errno::EACCES if path == blocked
      super(path, entry)
    end
    updates.define_singleton_method(:remove_staging) { |*| raise Errno::EACCES }
    2.times { updates.poll(manual: true).join }
    assert_equal :ready, updates.state[:status]
    assert_includes JSON.parse(@profile.get("update_cleanup")).fetch("installers"), @manifest
    installed = trial(current: "0.0.3")
    installed.instance_variable_get(:@staging_cleanup)&.join
    refute File.exist?(blocked)
  end

  def test_a_locked_first_receipt_can_be_published_without_a_second_download
    updates = trial
    updates.define_singleton_method(:publish_receipt) { raise Errno::EACCES }
    updates.poll.join
    assert_equal :error, updates.state[:status]
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    reopened = trial
    assert_raises(Faqieh::Release::Invalid) { reopened.install }
    reopened.poll(manual: true).join
    assert_equal 0, reopened.requests.count { it.path.end_with?(".exe") }
    reopened.install
    assert_equal updates.package, reopened.launched
  end

  def test_a_failed_timestamp_read_does_not_interrupt_polling_or_a_manual_retry
    @profile.define_singleton_method(:get) do |key|
      raise SQLite3::IOException if key == "updates_at"
      super(key)
    end
    updates = trial
    assert_nil updates.poll
    assert_empty updates.requests
    updates.poll(manual: true).join
    assert_equal :ready, updates.state[:status]
  end

  def test_a_failed_cleanup_or_timestamp_write_does_not_leave_the_update_checking
    @profile.define_singleton_method(:set) do |key, value|
      raise SQLite3::FullException if key == "update_cleanup"
      raise SQLite3::IOException if key == "updates_at"
      super(key, value)
    end
    updates = trial
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    @online = false
    restored = trial
    restored.install
    assert_equal updates.package, restored.launched
  end

  def test_an_unreadable_attempt_setting_keeps_a_verified_installer_available
    @profile.define_singleton_method(:get) do |key|
      raise SQLite3::IOException if key == "install_target"
      super(key)
    end
    updates = trial
    updates.poll.join
    assert_equal :ready, updates.state[:status]
    @online = false
    reopened = trial
    assert_equal :ready, reopened.state[:status]
    reopened.install
    assert_equal updates.package, reopened.launched
  end

  def test_a_previous_cleanup_record_can_remove_only_verified_bytes_after_a_corrupt_receipt
    previous = trial
    previous.poll.join
    folder = File.join(@dir, "updates")
    @profile.set("update_cleanup", @manifest)
    File.write(File.join(folder, "verified.json"), "null")
    @profile.define_singleton_method(:get) do |key|
      raise SQLite3::IOException if key == "install_target"
      super(key)
    end
    assert_equal :error, trial.state[:status]
    assert_empty Dir.children(folder)
    assert_nil @profile.get("update_cleanup")
  end

  def test_reopening_after_interruption_at_either_side_of_receipt_publication
    previous = trial
    previous.poll.join
    newer = offer(trial, "0.0.3")
    folder = File.join(@dir, "updates")
    receipt = File.join(folder, "verified.json")
    [previous, newer].each do |committed|
      [previous, newer].each { |entry| File.binwrite(File.join(folder, entry.package), entry.package) }
      @profile.set("update_cleanup", JSON.generate([previous.manifest, newer.manifest]))
      File.binwrite(receipt, committed.manifest)
      resumed = trial
      assert_equal [committed.package, "verified.json"].sort, Dir.children(folder).sort
      resumed.install
      assert_equal committed.package, resumed.launched
    end
  end

  def test_a_missing_receipt_after_a_transient_failure_finishes_checking
    updates = offer(locked_receipt, "0.0.1")
    updates.define_singleton_method(:read_receipt) { raise Errno::ENOENT }
    updates.poll(manual: true).join
    assert_equal :current, updates.state[:status]
    assert_nil updates.state[:available]
  end

  def test_online_retry_stays_checking_while_verifying_the_local_package
    trial.poll.join
    locked = Class.new(Trial) do
      attr_reader :during_check
      def read_receipt
        return super if @opened
        @opened = true
        raise Errno::EACCES
      end

      def verify_package(*)
        @during_check = state[:status]
        super
      end
    end
    updates = locked.new(@profile, online: -> { true }, platform: "windows-x86_64", key: @key)
    updates.requests = []
    files = Faqieh::Release.files("0.0.1")
    files.each_value { |file| File.binwrite(File.join(@dir, file), file) }
    updates.manifest = Sign.envelope(@dir, "0.0.1", @key)
    updates.poll(manual: true).join
    assert_equal :checking, updates.during_check
    assert_equal :ready, updates.state[:status]
    assert_equal "0.0.2", updates.state[:available]
    assert_equal 1, updates.requests.size
  end

  def test_missing_receipt_discards_only_the_installer_named_by_the_verified_manifest
    updates = trial
    updates.poll.join
    folder = File.join(@dir, "updates")
    File.delete(File.join(folder, "verified.json"))
    File.write(File.join(folder, "personal.exe"), "keep")
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_equal :error, updates.state[:status]
    assert_nil updates.launched
    assert_equal ["personal.exe"], Dir.children(folder)
  end

  def test_reopening_retires_a_corrupt_package_but_preserves_unrecognized_bytes
    updates = trial
    updates.poll.join
    path = File.join(@dir, "updates", updates.package)
    File.write(path, "wrong")
    reopened = trial
    assert_equal :error, reopened.state[:status]
    refute File.exist?(path)
    assert_equal ["wrong"], Dir[path + ".unverified-*"].map { File.read(it) }
    assert reopened.state[:preserved]
    refute File.exist?(File.join(File.dirname(path), "verified.json"))
  end

  def test_same_size_mismatches_are_preserved_without_rehashing_on_each_launch
    updates = trial
    path = File.join(@dir, "updates", updates.package)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "x" * updates.package.bytesize)
    updates.poll.join
    reopened = Class.new(Trial) do
      def verify_package(path, entry)
        raise "hashed the same mismatch again" if path.include?(".unverified-")
        super
      end
    end.new(@profile, online: -> { false }, platform: "windows-x86_64", key: @key)
    assert reopened.state[:preserved]
    assert_equal :ready, reopened.state[:status]
  end

  def test_install_keeps_a_verified_offline_retry_when_the_profile_fills
    updates = trial
    updates.poll.join
    @profile.define_singleton_method(:set) do |key, value|
      raise SQLite3::FullException if key == "install_target"
      super(key, value)
    end
    @online = false
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_nil updates.launched
    assert_equal :install_space, updates.state[:status]
    updates.inspection = 7
    updates.install
    assert_equal :installation_files, updates.state[:status]
    assert_nil updates.launched
    @profile.singleton_class.remove_method(:set)
    updates.inspection = 0
    updates.install
    assert_equal updates.package, updates.launched
  end

  def test_a_blocked_install_can_clear_the_attempt_without_reading_it
    updates = trial
    updates.poll.join
    @profile.set("install_target", "0.0.2")
    @profile.define_singleton_method(:get) do |key|
      raise SQLite3::IOException if key == "install_target"
      super(key)
    end
    updates.inspection = 7
    updates.install
    assert_equal :installation_files, updates.state[:status]
    @profile.singleton_class.remove_method(:get)
    assert_nil @profile.get("install_target")
    assert_equal :ready, trial.state[:status]
  end

  def test_blocked_retry_after_a_rollback_returns_to_ready_once_the_folder_is_clear
    root, local = ENV.values_at("WERB_ROOT", "LOCALAPPDATA")
    ENV["LOCALAPPDATA"] = @dir
    ENV["WERB_ROOT"] = File.join(@dir, "Programs", "Faqieh")
    updates = trial
    updates.poll.join
    updates.install
    previous = trial
    assert_equal :install_failed, previous.state[:status]
    refute previous.state.key?(:folder)
    previous.inspection = 7
    previous.install
    assert_equal :installation_files, previous.state[:status]
    assert_equal File.expand_path(ENV["WERB_ROOT"]), File.expand_path(previous.state.fetch(:folder))
    assert_nil @profile.get("install_target")
    previous.inspection = 0
    previous.poll(manual: true).join
    assert_equal :ready, previous.state[:status]
    refute previous.state.key?(:folder)
    assert_nil previous.launched
  ensure
    ENV["WERB_ROOT"], ENV["LOCALAPPDATA"] = root, local
  end

  def test_a_missing_windows_helper_keeps_the_receipt_and_explains_how_to_repair_the_app
    updates = trial
    updates.poll.join
    updates.define_singleton_method(:check_installation) { raise Errno::ENOENT }
    updates.install
    assert_equal :inspection_failed, updates.state[:status]
    assert_nil updates.launched
    assert_nil @profile.get("install_target")
    assert_equal :ready, trial.state[:status]
  end

  def test_returning_to_a_blocked_installation_after_shutdown_reports_the_folder_issue
    updates = trial
    updates.poll.join
    updates.install
    previous = trial
    previous.inspection = 7
    previous.poll(manual: true).join
    assert_equal :installation_files, previous.state[:status]
    assert_nil previous.launched
    assert_nil @profile.get("install_target")
    previous.poll(manual: true).join
    assert_equal :installation_files, previous.state[:status]
    previous.inspection = 0
    previous.poll(manual: true).join
    assert_equal :ready, previous.state[:status]
  end

  def test_replacement_keeps_the_receipt_until_the_new_window_reads_state
    running = trial
    running.poll.join
    running.install
    FileUtils.mkdir_p(File.join(@dir, "tmp"))
    token = SecureRandom.hex(16)
    marker = File.join(@dir, "tmp", "started-#{token}")
    ENV["FAQIEH_UPDATE_START"] = token
    replacement = trial(current: "0.0.2")
    refute File.exist?(marker)
    assert_equal :install_failed, trial.state[:status]
    verifying = Queue.new
    release = Queue.new
    replacement.define_singleton_method(:verify_package) do |path, entry|
      verifying << true
      release.pop
      super(path, entry)
    end
    replacement.confirm_start
    assert File.exist?(marker)
    assert verifying.pop(timeout: 3)
    assert_equal :current, replacement.state[:status]
    release << true
    replacement.stop
    assert_empty Dir[File.join(@dir, "updates", "*")]
    File.delete(marker)
    replacement.confirm_start
    refute File.exist?(marker)
  ensure
    release&.close
    replacement&.stop
    ENV.delete("FAQIEH_UPDATE_START")
  end

  def test_an_unwritable_mac_installation_is_not_prompted_to_restart
    root = ENV["WERB_ROOT"]
    ENV["WERB_ROOT"] = File.join(@dir, "unavailable.app", "Contents", "Resources")
    updates = trial(platform: "macos-arm64")
    updates.poll.join
    assert_equal :move_app, updates.state[:status]
    assert_nil updates.launched
    FileUtils.mkdir_p(ENV["WERB_ROOT"])
    assert_equal :ready, trial(platform: "macos-arm64").state[:status]
  ensure
    ENV["WERB_ROOT"] = root
  end

  def test_future_minor_and_major_releases_are_ordered_numerically
    assert Faqieh::Release.newer?("0.1.0", "0.0.99")
    assert Faqieh::Release.newer?("1.0.0", "0.10.12")
    refute Faqieh::Release.newer?("0.9.99", "0.10.0")
    %w[0.0.0 1.0 01.2.3 1.02.3 1.0.0-rc].each do |version|
      assert_raises(Faqieh::Release::Invalid) { Faqieh::Release.files(version) }
    end
  end

  def test_an_install_that_cannot_launch_leaves_a_clean_retry
    updates = trial
    updates.poll.join
    updates.define_singleton_method(:launch) { |*| raise Errno::EACCES }
    assert_raises(Faqieh::Release::Invalid) { updates.install }
    assert_nil @profile.get("install_target")
    assert_equal :install_failed, updates.state[:status]
    assert File.exist?(File.join(@dir, "updates", "verified.json"))
    assert_equal :ready, trial.state[:status]
    @online = false
    updates.singleton_class.remove_method(:launch)
    updates.install
    assert_equal updates.package, updates.launched
    assert_equal 2, updates.requests.size
  end

  def test_a_relocated_windows_app_requires_reinstallation_in_the_default_folder
    old = ENV.to_h.slice("WERB_ROOT", "LOCALAPPDATA")
    ENV["LOCALAPPDATA"] = @dir
    ENV["WERB_ROOT"] = File.join(@dir, "elsewhere")
    updates = trial
    updates.poll.join
    assert_equal :reinstall, updates.state[:status]
    @online = false
    updates.show_installer
    assert_equal File.join(@dir, "updates", updates.package), updates.revealed
    assert_nil updates.launched
    ENV["WERB_ROOT"] = File.join(@dir, "Programs", "Faqieh")
    assert_equal :ready, trial.state[:status]
  ensure
    %w[WERB_ROOT LOCALAPPDATA].each { |key| ENV[key] = old[key] }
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
