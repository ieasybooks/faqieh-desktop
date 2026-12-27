require "fileutils"
require "open3"
require "securerandom"
require "net/http"
require "tempfile"
require_relative "release"
require_relative "device"
require_relative "download_space"

module Faqieh
  class Updates
    Interrupted = Class.new(StandardError)
    Metered = Class.new(Interrupted)
    STAGING_NAMES = %w[installer.part installer-retry.part].freeze
    HOSTS = %w[github.com release-assets.githubusercontent.com objects.githubusercontent.com].freeze
    KEY = File.expand_path("../../update.pem", __dir__)
    FOLDER_ISSUES = [:installation_files, :inspection_failed, :installation_backup].freeze

    def self.platform
      return "windows-x86_64" if Gem.win_platform?
      return RUBY_PLATFORM.include?("arm64") ? "macos-arm64" : "macos-x86_64" if RUBY_PLATFORM.include?("darwin")
      "apt"
    end

    def initialize(profile, online:, platform: Updates.platform, current: ENV.fetch("WERB_VERSION", "0.0.1"), key: nil, metered: -> { false })
      @profile, @online, @platform, @current = profile, online, platform, current
      @metered = metered
      @key = key || (OpenSSL::PKey.read(File.read(KEY)) if File.file?(KEY))
      @dir = File.join(profile.directory, "updates")
      @startup = ENV.delete("FAQIEH_UPDATE_START")
      @lock = Mutex.new
      @status = @platform == "apt" ? :apt : @key ? :current : :development
      @retry_at = 0
      @lock_delay = 60
      clear_window_requests if @platform.start_with?("windows")
      if @key && @platform != "apt"
        @installers = cleanup_receipts
        clear_old_staging
        load_pending
        check_preserved_files
      end
    end

    def restart?(root = ENV["WERB_ROOT"])
      return false unless @platform == "apt" && root
      !File.readlines(File.join(root, "desktop.conf"), chomp: true).include?("version=#{@current}")
    rescue SystemCallError
      true
    end

    def state
      @lock.synchronize do
        @status = :install_failed if @status == :installing && Time.now > @deadline
        state = {status: @status, version: @current, available: @pending&.fetch("version") || @candidate}
        check_preserved_files if @preserved
        state[:preserved] = @dir.tr("/", File::ALT_SEPARATOR || "/") if @preserved
        if FOLDER_ISSUES.include?(@status) && ENV["WERB_ROOT"]
          state[:folder] = File.expand_path(ENV["WERB_ROOT"]).tr("/", File::ALT_SEPARATOR || "/")
        end
        state
      end
    end

    def poll(manual: false)
      @lock.synchronize do
        retry_verification = @status == :verification_failed
        return if retry_verification && !manual
        return if @stopping || @startup || @thread&.alive? || !@online.call || [:development, :installing].include?(@status)
        now = Time.now.to_i
        unless manual
          return if now < @retry_at || (@retry_at.zero? && now - @profile.get("updates_at").to_i < 86_400)
          # apt-cache reads the local package lists without downloading.
          if @platform != "apt" && @metered.call
            @status = :deferred unless @pending
            return
          end
        end
        @status = :checking
        @thread = Thread.new do
          @staging_cleanup&.join
          check(retry_verification, manual)
        end
      rescue SQLite3::Exception
        # Do not let a temporarily unreadable check timestamp interrupt
        # connectivity checks or hide an already verified update.
        @retry_at = Time.now.to_i + 3600
        nil
      end
    end

    def stop
      @stopping = true
      @staging_cleanup&.join
      @thread&.join
    end

    # The native updater retains the previous installation until the new
    # web view has launched, loaded boot.js and read the local app state.
    def confirm_start
      @lock.synchronize do
        return unless @startup
        if /\A[0-9a-f]{32}\z/.match?(@startup)
          File.write(File.join(@profile.directory, "tmp", "started-#{@startup}"), "")
          # Hashing a large retired package must not delay the first
          # state response. The normal updater worker excludes checks
          # during cleanup and is joined before the profile closes.
          @thread = Thread.new { clear_receipt } if @installed_package
        end
        @startup = nil
      end
    end

    # Linked, unregistered and relocated installations need interactive
    # Setup. Reveal the verified installer without running it or quitting.
    def show_installer
      @lock.synchronize do
        raise Release::Invalid unless [:installation_backup, :reinstall].include?(@status) && @pending
        reveal(verified_package)
      end
    rescue SystemCallError, IOError, KeyError, ArgumentError
      raise Release::Invalid
    end

    def show_preserved
      @lock.synchronize do
        raise Release::Invalid unless @preserved && File.lstat(@dir).directory?
        command = if @platform.start_with?("windows")
          [File.join(ENV.fetch("SystemRoot"), "explorer.exe"), @dir.tr("/", "\\")]
        elsif @platform.start_with?("macos")
          ["/usr/bin/open", @dir]
        else
          [Device::HOST_ENV, "xdg-open", @dir]
        end
        Process.detach(Process.spawn(*command))
      end
    rescue SystemCallError, IOError, KeyError, ArgumentError
      raise Release::Invalid
    end

    def install
      @lock.synchronize do
        return if @status == :installing
        return if @status == :checking
        if @status == :verification_failed
          package = load_pending
          return if [:current, :move_app, :reinstall].include?(@status)
        end
        raise Release::Invalid unless [:ready, :install_failed, :install_space, *FOLDER_ISSUES].include?(@status) && @pending
        package ||= verified_package
        # Keep the window open and the verified package available for retry.
        # The updater checks again after the window and server have stopped.
        if (@blocked = installation_issue)
          @status = @blocked
          clear_target
          return
        end
        begin
          @profile.set("install_target", @pending["version"])
          launch(package, @pending)
        rescue Release::Invalid, SystemCallError, IOError, KeyError, ArgumentError, SQLite3::Exception => error
          # A launch failure says nothing about the package. Allow an
          # offline retry, which will verify the installer again.
          @status = DownloadSpace::FULL.any? { error.is_a?(it) } ? :install_space : :install_failed
          clear_target
          raise Release::Invalid
        end
        @deadline = Time.now + 90
        @status = :installing
      end
    end

    private

    # We hold the profile lock. Requests left when the last window closed
    # before its timer ran cannot be delivered to the new process.
    def clear_window_requests
      folder = File.join(@profile.directory, "tmp")
      return if File.symlink?(folder)
      Dir.glob("update-*", base: folder).each do |name|
        FileUtils.rm_f(File.join(folder, name)) if name.match?(/\Aupdate-\d+-\d+(?:\.part|(?:\.\d+)?\.exe)?\z/)
      end
    rescue SystemCallError
      # An inaccessible temporary folder must not prevent startup.
    end

    def receipt = File.join(@dir, "verified.json")

    def read_receipt
      envelope = File.binread(receipt)
      entry = Release.read(envelope, @key, @platform)
      yield envelope if block_given?
      entry
    end

    def verify_package(path, entry)
      raise Release::Invalid unless File.lstat(path).file?
      Release.verify!(path, entry, @key)
    end

    def verified_package
      # Even if the receipt disappeared we still have the name from the
      # signed manifest that supplied the current action.
      package = File.join(@dir, @pending.fetch("name"))
      entry = read_receipt
      raise Release::Invalid unless @pending == entry && Release.newer?(entry["version"], @current)
      verify_package(package, entry)
      package
    rescue Release::Invalid, Errno::ENOENT, KeyError, ArgumentError
      discard_pending
      raise Release::Invalid
    rescue SystemCallError, IOError
      # A scanner can temporarily hold the receipt or the installer. Leave
      # the current action available. Every retry verifies both again.
      raise Release::Invalid
    end

    def discard_pending
      @pending = @blocked = nil
      @status = :error
      clear_receipt
    end

    def reveal(package)
      explorer = File.join(ENV.fetch("SystemRoot"), "explorer.exe")
      Process.detach(Process.spawn(explorer, "/select,", File.expand_path(package).tr("/", "\\")))
    end

    def installation_issue
      return unless @platform.start_with?("windows")
      case check_installation
      when 0 then nil
      when 7 then :installation_files
      when 9 then :installation_backup
      else :inspection_failed
      end
    rescue SystemCallError, IOError, KeyError
      :inspection_failed
    end

    def check_installation
      root = ENV.fetch("WERB_ROOT")
      helper = File.join(root, "app", "runtime", "FaqiehUpdate.exe")
      Open3.capture2(helper, "--check-installation", root, err: File::NULL).last.exitstatus
    end

    def pending_status
      if @platform.start_with?("macos") && ENV["WERB_ROOT"]
        app = File.expand_path("../..", ENV["WERB_ROOT"])
        return :move_app unless File.writable?(app) && File.writable?(File.dirname(app))
      elsif @platform.start_with?("windows") && ENV["WERB_ROOT"] && ENV["LOCALAPPDATA"]
        target = File.expand_path("Programs/Faqieh", ENV["LOCALAPPDATA"])
        return :reinstall unless target.casecmp?(File.expand_path(ENV["WERB_ROOT"]))
      end
      attempted = install_target == @pending["version"]
      return :ready unless attempted || @blocked
      if (@blocked = installation_issue)
        # The installer refused before replacement. A later clean inspection
        # should offer the verified update again, without a rollback warning.
        clear_target
        return @blocked
      end
      attempted ? :install_failed : :ready
    end

    # A failure to read or forget an old attempt must not hide a verified
    # update or prevent opening the app. Install still checks the folder.
    def install_target
      @profile.get("install_target")
    rescue SQLite3::Exception
      nil
    end

    def clear_target
      @profile.run("DELETE FROM settings WHERE key='install_target'")
    rescue SQLite3::Exception
      nil
    end

    def load_pending
      entry = read_receipt { |envelope| remember_installer(envelope) }
      # A crash immediately after receipt publication can leave the
      # cleanup record one step behind the authoritative receipt.
      finish_staging if entry["name"] == @staged
      cleanup_installers { |name| name != entry["name"] }
      package = File.join(@dir, entry["name"])
      if Release.newer?(entry["version"], @current)
        verify_package(package, entry)
        @pending = entry
        @status = pending_status
        package
      elsif @startup
        @installed_package = package
      else
        clear_receipt
        @status = :current
      end
    rescue Errno::ENOENT
      if package || @status == :verification_failed
        discard_pending
      else
        cleanup_installers
        @status = :current if @status == :checking
      end
    rescue Release::Invalid
      discard_pending
    rescue SystemCallError, IOError
      @status = :verification_failed
    end

    def clear_receipt
      clear_target
      FileUtils.rm_f(receipt)
      cleanup_installers
    end

    def check(retry_verification, manual)
      if @platform == "apt"
        policy, status = Open3.capture2(Device::HOST_ENV.merge("LC_ALL" => "C"), "apt-cache", "policy", "faqieh", err: File::NULL)
        candidate = policy[/Candidate: (\d+\.\d+\.\d+)\s*$/, 1]
        @candidate = nil
        @candidate = candidate if status.success? && Release.newer?(candidate, @current)
        @status = :apt
      else
        envelope = +"".b
        fetch(URI("#{Release::BASE}/latest/download/updates.json"), 64 * 1024) { |chunk| envelope << chunk }
        entry = Release.read(envelope, @key, @platform)
        if Release.newer?(entry["version"], @pending&.fetch("version") || @current)
          download(envelope, entry, manual)
        elsif retry_verification
          load_pending
        else
          @status = @pending ? pending_status : :current
        end
      end
      @retry_at = 0
      @lock_delay = 60
      @profile.set("updates_at", Time.now.to_i)
    rescue SQLite3::Exception
      # A failed timestamp write after publication must not hide the update.
      @status = retry_verification ? :verification_failed : :error if @status == :checking
      @retry_at = Time.now.to_i + 3600
    rescue Interrupted => error
      @status = error.is_a?(Metered) ? :deferred : :interrupted
      @status = :verification_failed if retry_verification
      @status = pending_status if @pending
      # Even a manual check after a recent success can be interrupted.
      # Recheck on reconnect, subject to the normal metering policy.
      @retry_at = Time.now.to_i
    rescue Errno::EACCES, Errno::EPERM, Errno::EBUSY
      @status = retry_verification ? :verification_failed : :error
      @status = pending_status if @pending
      @retry_at = Time.now.to_i + @lock_delay
      @lock_delay = [@lock_delay * 2, 3600].min
    rescue *DownloadSpace::FULL
      @status = retry_verification ? :verification_failed : :space
      @status = pending_status if @pending
      @retry_at = Time.now.to_i + 3600
    rescue Release::Invalid, OpenSSL::OpenSSLError, Net::HTTPBadResponse, SocketError, SystemCallError, Timeout::Error, IOError, URI::InvalidURIError
      @status = retry_verification ? :verification_failed : :error
      @status = pending_status if @pending
      @retry_at = Time.now.to_i + 3600
    end

    # Keep signed cleanup receipts for both sides of a package swap until
    # the obsolete file is gone. Only verified.json authorizes installation.
    def cleanup_receipts
      saved = @profile.get("update_cleanup")
      return [] unless saved
      # Earlier profiles stored a single signed envelope or a list.
      record = JSON.parse(saved)
      return record.grep(String) if record.is_a?(Array)
      return [saved] unless record.is_a?(Hash) && record["installers"].is_a?(Array)
      @staged = record["staged"]
      record["installers"].grep(String)
    rescue SQLite3::Exception, JSON::ParserError
      []
    end

    def save_cleanup_receipts
      record = {installers: @installers, staged: @staged}
      @profile.set("update_cleanup", @installers.empty? ? nil : JSON.generate(record))
    rescue SQLite3::Exception
      # Cleanup is best effort. The on-disk receipt survives a full profile.
    end

    def remember_installer(envelope, staged: nil)
      known = @installers.include?(envelope)
      return if known && (!staged || staged == @staged)
      @staged = staged if staged
      @installers << envelope unless known
      save_cleanup_receipts
    end

    def finish_staging
      @staged = nil
      save_cleanup_receipts
    end

    def cleanup_installers
      removed = @installers.reject! do |envelope|
        retry_duplicates = false
        entry = Release.read(envelope, @key, @platform)
        retry_duplicates = cleanup_duplicates(entry)
        next false if block_given? && !yield(entry["name"])
        # A locked receipt can leave the next package at its final name.
        # Retain it across restarts for verification by a fresh check.
        next false if entry["name"] == @staged && Release.newer?(entry["version"], @current)
        file = File.join(@dir, entry["name"])
        identity = installer_identity(file)
        next !retry_duplicates unless identity
        begin
          verify_package(file, entry)
          File.unlink(file) if installer_identity(file) == identity
        rescue Release::Invalid
          # A receipt proves the expected name, not the current contents.
          preserve_package(file, identity, different: true)
        end
        !retry_duplicates
      rescue Errno::ENOENT, Release::Invalid
        !retry_duplicates # Gone or replaced. A locked duplicate may still need verification.
      rescue SystemCallError, IOError
        false # A scanner may still hold the file. Retry on the next launch.
      end
      save_cleanup_receipts if removed
      check_preserved_files
    end

    def check_preserved_files
      @preserved = Dir.glob("*.unverified-*", base: @dir).any? { it.match?(/\.unverified-[0-9a-f]{24}(?:\.kept)?\z/) }
    rescue SystemCallError
      # An inaccessible folder must not block startup.
    end

    # A temporarily unreadable file can be a complete second copy. Retry
    # verification after it was moved aside and on later launches. Leave
    # unknown bytes intact and tell the reader where to find them.
    def cleanup_duplicates(entry)
      retry_later = false
      Dir.glob("#{entry['name']}.unverified-*", base: @dir) do |name|
        next unless name.match?(/\.unverified-[0-9a-f]{24}\z/)
        path = File.join(@dir, name)
        identity = installer_identity(path)
        next unless identity
        status = inspect_installer(path, entry)
        next unless installer_identity(path) == identity
        case status
        when :verified then File.unlink(path)
        when :different then preserve_package(path, identity, different: true, original: entry["name"])
        when :unreadable then retry_later = true
        end
      rescue Release::Invalid, Errno::ENOENT
        next
      rescue SystemCallError, IOError
        retry_later = true
      end
      retry_later
    end

    # A proven mismatch never needs another full read. Temporarily
    # unreadable files still need a later verification attempt.
    def preserve_package(path, identity, different:, original: File.basename(path))
      raise Release::Invalid unless installer_identity(path) == identity
      destination = File.join(@dir, "#{original}.unverified-#{SecureRandom.hex(12)}")
      File.rename(path, different ? destination + ".kept" : destination)
    end

    def publish_receipt
      return Device::Windows.move(receipt + ".part", receipt, replace: true) if Gem.win_platform?
      File.rename(receipt + ".part", receipt)
      sync_folder
    end

    def sync_folder
      File.open(@dir, &:fsync) unless Gem.win_platform?
    rescue SystemCallError, IOError
      # Some volumes support syncing files but not directories.
    end

    def installer_identity(package)
      stat = File.lstat(package)
      raise Release::Invalid unless stat.file?
      [stat.dev, stat.ino, stat.size, stat.mtime]
    rescue Errno::ENOENT
      nil
    end

    def inspect_installer(package, entry)
      verify_package(package, entry)
      :verified
    rescue Release::Invalid
      :different
    rescue SystemCallError, IOError
      :unreadable
    end

    def stage(path)
      FileUtils.rm_f(path)
      File.open(path, "wbx", 0o600) do |output|
        yield output
        output.fsync
      end
    end

    # Prior builds used the release name for their exclusive staging file.
    # Only remove our own temporary names, never a link or a directory.
    def clear_old_staging
      Dir.glob("Faqieh-*.part", base: @dir) do |name|
        version = name[/\AFaqieh-(\d+\.\d+\.\d+)-/, 1]
        next unless version && Release::VERSION.match?(version)
        next unless name == "#{Release.files(version)[@platform]}.part"
        path = File.join(@dir, name)
        File.unlink(path) if File.lstat(path).file?
      rescue SystemCallError
        next
      end
      # Setup may have been run manually while publication was blocked.
      # Only the next download needs to wait for a large staging file to
      # be verified. Keep startup and the first state request independent.
      paths = STAGING_NAMES.map { |name| File.join(@dir, name) }
      return unless paths.any? { |path| File.exist?(path) }
      obsolete = @installers.filter_map do |envelope|
        entry = Release.read(envelope, @key, @platform)
        entry unless Release.newer?(entry["version"], @current)
      rescue Release::Invalid
        nil
      end
      return if obsolete.empty?
      @staging_cleanup = Thread.new { paths.each { |path| retire_staging(path, obsolete) } }
    end

    def retire_staging(path, obsolete)
      identity = installer_identity(path)
      return unless identity
      obsolete.each do |entry|
        next unless inspect_installer(path, entry) == :verified
        File.unlink(path) if installer_identity(path) == identity
        break
      end
    rescue SystemCallError, IOError, Release::Invalid
      # A scanner can hold the previous download across restarts.
    end

    def available_space = Device.free_bytes(@dir)

    def with_headroom(bytes)
      begin
        raise Errno::ENOSPC if available_space < bytes + DownloadSpace::HEADROOM
      rescue Device::SpaceUnavailable
        # If the volume cannot report free space, hold the reserve for
        # the duration of the write. The filesystem enforces the quota.
        return Tempfile.create("headroom", @dir, anonymous: true) do |file|
          DownloadSpace.write_blocks(file, DownloadSpace::HEADROOM)
          yield file
        end
      end
      yield
    end

    def staging_path
      # Prefer an existing download even if a folder or link blocking
      # the primary name has disappeared since the previous launch.
      vacant = nil
      STAGING_NAMES.each do |name|
        path = File.join(@dir, name)
        return path if installer_identity(path)
        vacant ||= path
      rescue Release::Invalid
        next
      end
      vacant || raise(Release::Invalid)
    end

    def stage_installer(path, entry, manual)
      if (identity = installer_identity(path))
        case inspect_installer(path, entry)
        when :verified then return
        when :unreadable
          # Wait out a temporary scanner lock. An explicit retry after
          # another failed read or the backoff cap can repair bad storage.
          retry_read = @unreadable_stage == identity
          @unreadable_stage = identity
          raise Errno::EACCES unless (manual && retry_read) || @lock_delay >= 3600
        end
        raise Release::Invalid unless installer_identity(path) == identity
        File.unlink(path)
      end
      @unreadable_stage = nil
      raise Metered if !manual && @metered.call
      uri = URI("#{Release::BASE}/download/v#{entry["version"]}/#{entry["name"]}")
      discard = true
      with_headroom(entry["bytes"]) do
        stage(path) do |output|
          fetch(uri, entry["bytes"]) do |chunk|
            raise Metered if !manual && @metered.call
            output.write(chunk)
          end
        end
      end
      # A scanner can open a completed download before its first read.
      # Retain it for verification on retry, never for unchecked use.
      discard = false
      begin
        verify_package(path, entry)
      rescue Release::Invalid
        discard = true
        raise
      rescue SystemCallError, IOError
        yield # Keep the signed cleanup record even if the first read failed.
        raise
      end
    ensure
      FileUtils.rm_f(path) if discard
    end

    def download(envelope, entry, manual)
      FileUtils.mkdir_p(@dir, mode: 0o700)
      package = File.join(@dir, entry["name"])
      existing = installer_identity(package)
      status = inspect_installer(package, entry) if existing
      reuse = status == :verified
      # A Windows scanner can block the final rename. Retain at most one
      # staged installer and verify it against this check's signed manifest.
      unless reuse
        staged = staging_path
        stage_installer(staged, entry, manual) { remember_installer(envelope, staged: entry["name"]) }
      end
      # Record the new package before publishing it. A crash on either
      # side of the receipt rename is recoverable on the next launch.
      remember_installer(envelope, staged: entry["name"])
      stage(receipt + ".part") { |output| output.write(envelope) }
      raise Release::Invalid unless installer_identity(package) == existing
      unless reuse
        # A power loss can leave an incomplete installer without a receipt.
        # Keep unrecognized bytes under a separate, non-executable name.
        preserve_package(package, existing, different: status == :different) if existing
        Device.publish_file(staged, package)
        published = true
        sync_folder
      end
      # If the receipt is locked the old one remains authoritative. Leave
      # the new package for the next check to verify and reuse.
      publish_receipt
      finish_staging
      cleanup_installers { |name| name != entry["name"] }
      @pending = entry
      @status = pending_status
    ensure
      FileUtils.rm_f(staged) if published
      FileUtils.rm_f(receipt + ".part") if package
      check_preserved_files
    end

    def fetch(uri, limit, redirects = 4, &write)
      raise Interrupted if @stopping || !@online.call
      raise Release::Invalid unless uri.is_a?(URI::HTTPS) && !uri.userinfo && HOSTS.include?(uri.host) && uri.port == 443
      target = nil
      Net::HTTP.start(uri.host, uri.port, **Device.https, max_retries: 0,
                      open_timeout: 4, read_timeout: 10) do |http|
        raise Interrupted if @stopping || !@online.call
        http.request(Net::HTTP::Get.new(uri, "Accept-Encoding" => "identity")) do |response|
          if response.is_a?(Net::HTTPRedirection) && redirects.positive? && response["Location"]
            target = uri + response["Location"]
          else
            raise Release::Invalid unless response.code == "200"
            response.read_body do |chunk|
              raise Interrupted if @stopping || !@online.call
              limit -= chunk.bytesize
              raise Release::Invalid if limit.negative?
              write.call(chunk)
            end
          end
        end
      end
      fetch(target, limit, redirects-1, &write) if target
    end

    def launch(package, entry)
      root = ENV.fetch("WERB_ROOT")
      window = Integer(ENV.fetch("FAQIEH_WINDOW_PID"))
      raise Release::Invalid unless window.positive?
      if @platform.start_with?("macos")
        helper = File.expand_path("../MacOS/FaqiehUpdate", root)
        app = File.expand_path("../..", root)
        Process.detach(Process.spawn(helper, app, package, entry["version"], entry["signature"], window.to_s, Process.pid.to_s, pgroup: true))
      else
        # A previous helper may still have its backup notice open. Give
        # each window its own executable next to its restart request.
        port = Integer(ENV.fetch("WERB_PORT"))
        marker = File.join(@profile.directory, "tmp", "update-#{window}-#{port}")
        suffix = SecureRandom.random_number(1 << 48)
        helper = "#{marker}.#{suffix}.exe"
        File.open(helper, "wbx") { |out| IO.copy_stream(File.join(root, "app", "runtime", "FaqiehUpdate.exe"), out) }
        File.write(marker + ".part", [entry["version"], entry["sha256"], Process.pid, @profile.language, suffix].join("|"))
        File.rename(marker + ".part", marker)
      end
    end
  end
end
