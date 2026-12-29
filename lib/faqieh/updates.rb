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
    RequestFailed = Class.new(Release::Invalid)
    STAGING_NAMES = %w[installer.part installer-retry.part].freeze
    NETWORK_ERRORS = [Timeout::Error, SocketError, EOFError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse].freeze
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
      @network_delay = 60
      @network_generation = 0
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

    def poll(manual: false, reconnected: false)
      @lock.synchronize do
        @network_generation += 1 if reconnected
        retry_verification = @status == :verification_failed
        return if retry_verification && !manual
        return if @stopping || @startup || @thread&.alive? || !@online.call || [:development, :installing].include?(@status)
        now = Time.now.to_i
        @retry_at = now if @failed_network && @failed_network != @network_generation
        unless manual
          return if now < @retry_at || (@retry_at.zero? && now - @profile.get("updates_at").to_i < 86_400)
          # apt-cache reads the local package lists without downloading.
          if @platform != "apt" && @metered.call
            @status = :deferred unless @pending
            return
          end
        end
        @status = :checking
        @failed_network = nil
        @checking_network = @network_generation
        @thread = Thread.new do
          @staging_cleanup.join(0.1) while !@stopping && @staging_cleanup&.alive?
          check(retry_verification, manual) unless @stopping
        end
      rescue SQLite3::Exception
        # Do not let a temporarily unreadable check timestamp interrupt
        # connectivity checks or hide an already verified update.
        @retry_at = Time.now.to_i + 3600
        nil
      end
    end

    def stop
      # The staging worker only reads files outside this lock. It can
      # finish a large hash after stop, but can no longer remove anything.
      @lock.synchronize { @stopping = true }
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
      cleanup_installers { |name| name != entry["name"] }
      package = File.join(@dir, entry["name"])
      if Release.newer?(entry["version"], @current)
        verify_package(package, entry)
        # A matching receipt can also name an unreadable package whose
        # repair was interrupted. Only a verified file proves publication.
        finish_staging(reused: entry) if entry["name"] == @staged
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
        # Reclaim withdrawn packages before budgeting their replacement.
        retiring = retire_withdrawn(entry, retry_verification) || []
        if Release.newer?(entry["version"], @pending&.fetch("version") || @current)
          download(envelope, entry, manual, retiring)
        elsif retry_verification
          load_pending
        else
          @status = @pending ? pending_status : :current
        end
      end
      @retry_at = 0
      @lock_delay = 60
      @network_delay = 60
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
      retry_after_lock
    rescue *DownloadSpace::FULL
      @status = retry_verification ? :verification_failed : :space
      @status = pending_status if @pending
      # A scanner may still hold the bytes needed for the replacement.
      if retiring&.any?
        retry_after_lock
      else
        @retry_at = Time.now.to_i + 3600
      end
    rescue *NETWORK_ERRORS
      # A blocked network read may time out before or after the monitor
      # observes the outage. A new connection may retry immediately.
      @failed_network = @checking_network
      @status = @online.call ? :error : :interrupted
      @status = :verification_failed if retry_verification
      @status = pending_status if @pending
      # Brief drops can fall between connectivity probes.
      @retry_at = Time.now.to_i + @network_delay
      @network_delay = [@network_delay * 2, 3600].min
    rescue Release::Invalid, OpenSSL::OpenSSLError, SystemCallError, IOError, URI::InvalidURIError
      @status = retry_verification ? :verification_failed : :error
      @status = pending_status if @pending
      @retry_at = Time.now.to_i + 3600
    end

    def retry_after_lock
      @retry_at = Time.now.to_i + @lock_delay
      @lock_delay = [@lock_delay * 2, 3600].min
    end

    # Keep signed cleanup receipts for both sides of a package swap until
    # the obsolete file is gone. Only verified.json authorizes installation.
    def cleanup_receipts
      @unreadable = {}
      @parts = {}
      saved = @profile.get("update_cleanup")
      return [] unless saved
      # Earlier profiles stored a single signed envelope or a list.
      record = JSON.parse(saved)
      return record.grep(String) if record.is_a?(Array)
      return [saved] unless record.is_a?(Hash) && record["installers"].is_a?(Array)
      installers = record["installers"].grep(String)
      @staged = record["staged"]
      if record["parts"].is_a?(Hash)
        @parts = record["parts"].slice(*STAGING_NAMES).select { |_, part| part.is_a?(Hash) }
      elsif @staged
        # Legacy profiles named only the active release. The other slot
        # could hold a different signed installer, even one of equal size.
        candidates = recorded_installers(installers).map { |entry| entry["name"] }
        STAGING_NAMES.each do |name|
          @parts[name] = {"candidates" => candidates} unless staging_absent?(File.join(@dir, name))
        end
        partial = record["partial"]
        if partial.is_a?(Array) && partial.last.is_a?(Array) && STAGING_NAMES.include?(partial.last.first)
          @parts[partial.last.first] = {"package" => @staged, "partial" => partial}
        end
      end
      @unreadable = record["unreadable"].slice(*STAGING_NAMES) if record["unreadable"].is_a?(Hash)
      installers
    rescue SQLite3::Exception, JSON::ParserError
      []
    end

    def save_cleanup_receipts
      record = {installers: @installers, staged: @staged, parts: @parts, unreadable: @unreadable}
      @profile.set("update_cleanup", @installers.empty? && @unreadable.empty? ? nil : JSON.generate(record))
    rescue SQLite3::Exception
      # Cleanup is best effort. The on-disk receipt survives a full profile.
    end

    def remember_installer(envelope, staged: nil, path: nil, partial: nil)
      known = @installers.include?(envelope)
      return if known && !staged
      @staged = staged if staged
      # Either staging name can be scanner-held across publication of
      # the other one. Keep their cleanup records independent.
      @parts[File.basename(path)] = {"package" => staged, "partial" => partial} if path
      @installers << envelope unless known
      save_cleanup_receipts
    end

    def finish_staging(published = nil, reused: nil)
      @staged = nil
      clear_repair(reused) if reused
      if published
        @parts.delete(File.basename(published))
        @unreadable.delete(File.basename(published))
      end
      save_cleanup_receipts
    end

    # The original installer verified after all. Only discard a repair
    # prefix whose file identity and signed release still match.
    def clear_repair(entry)
      @parts.delete_if do |name, part|
        next false unless part["package"] == entry["name"]
        path = File.join(@dir, name)
        identity = installer_identity(path)
        next false unless identity && partial_download?(path, identity, entry)
        remove_staging(path, identity)
        @unreadable.delete(name)
        true
      rescue Release::Invalid, SystemCallError, IOError
        false # Retry a scanner-held repair during startup cleanup.
      end
    end

    def recorded_installers(installers = @installers)
      installers.filter_map do |envelope|
        Release.read(envelope, @key, @platform)
      rescue Release::Invalid
        nil
      end
    end

    def staging_candidate?(name)
      @parts.any? { |_, part| part["package"] == name || Array(part["candidates"]).include?(name) }
    end

    def protected_installer(retry_verification)
      retry_verification ? read_receipt["name"] : @pending&.fetch("name")
    rescue Errno::ENOENT
      # The receipt disappeared after the failed read. Continue to protect
      # any installer we already verified in this session.
      @pending&.fetch("name")
    end

    # Every retained signed record gets another chance after a lock, even
    # when a different installer has since taken over the staging slot.
    def retire_withdrawn(latest, retry_verification)
      entries = recorded_installers.select { |entry| Release.newer?(entry["version"], latest["version"]) }
      return if entries.empty?
      # A verified receipt protects its installer even if the installer
      # itself could not be read at startup. Don't guess if the receipt is locked.
      protected_name = protected_installer(retry_verification)
      entries.reject! { |entry| entry["name"] == protected_name }
      return if entries.empty?
      names = entries.map { |entry| entry["name"] }
      STAGING_NAMES.each do |part|
        owner = @parts.dig(part, "package")
        next if owner && !names.include?(owner)
        retire_staging(File.join(@dir, part), entries)
      end
      finish_staging if names.include?(@staged)
      cleanup_installers { |name| names.include?(name) }
      names & recorded_installers.map { |entry| entry["name"] }
    rescue Release::Invalid, SystemCallError, IOError
      # Leave an unconfirmed offline retry intact.
    end

    def cleanup_installers
      removed_parts = @parts.reject! { |name, _| staging_absent?(File.join(@dir, name)) }
      removed_locks = @unreadable.reject! { |name, _| staging_absent?(File.join(@dir, name)) }
      removed = @installers.reject! do |envelope|
        retry_cleanup = false
        entry = Release.read(envelope, @key, @platform)
        retry_cleanup = cleanup_duplicates(entry)
        retry_cleanup ||= staging_candidate?(entry["name"])
        # A manual Setup can leave only the staged file. The worker may
        # still be verifying it, or a scanner may have blocked the read.
        retry_cleanup ||= @retiring_staging&.include?(entry["name"])
        next false if block_given? && !yield(entry["name"])
        # A locked receipt can leave the next package at its final name.
        # Retain it across restarts for verification by a fresh check.
        next false if entry["name"] == @staged && Release.newer?(entry["version"], @current)
        file = File.join(@dir, entry["name"])
        identity = installer_identity(file)
        next !retry_cleanup unless identity
        begin
          verify_package(file, entry)
          File.unlink(file) if installer_identity(file) == identity
        rescue Release::Invalid
          # A receipt proves the expected name, not the current contents.
          preserve_package(file, identity, different: true)
        end
        !retry_cleanup
      rescue Errno::ENOENT, Release::Invalid
        !retry_cleanup # Gone or replaced. Another copy may still need verification.
      rescue SystemCallError, IOError
        false # A scanner may still hold the file. Retry on the next launch.
      end
      save_cleanup_receipts if removed || removed_parts || removed_locks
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
      identity_of(File.lstat(package))
    rescue Errno::ENOENT
      nil
    end

    def identity_of(stat)
      raise Release::Invalid unless stat.file?
      [stat.dev, stat.ino, stat.size, stat.mtime]
    end

    # On Windows fstat reports a CRT device number, while lstat uses the
    # drive. Resolve the volume from the staging directory, as Storage does.
    def staging_handle_id(stat, windows: Gem.win_platform?)
      [windows ? File.stat(@dir).dev : stat.dev, stat.ino]
    end

    def staging_token(path, identity)
      dev, ino, size, mtime = identity
      [File.basename(path), dev, ino, size, mtime.to_i, mtime.nsec]
    end

    def partial_download?(path, identity, entry)
      part = @parts[File.basename(path)]
      return false unless part && part["package"] == entry["name"] && identity[2].between?(1, entry["bytes"] - 1)
      part["partial"] == [entry["sha256"], staging_token(path, identity)] ||
        part["writing"] == [entry["sha256"], *identity.first(2)]
    end

    # A hard exit skips the interruption handler. Save the open file ID
    # before writing, then replace it with the exact closed-file token on
    # a handled interruption. Neither record can authorize publication.
    def record_transfer(envelope, entry, path, opened)
      previous = [@installers, @staged, @parts]
      part = {"package" => entry["name"], "writing" => [entry["sha256"], *opened]}
      @installers |= [envelope]
      @staged = entry["name"]
      @parts = @parts.merge(File.basename(path) => part)
      save_cleanup_receipts
      previous
    end

    def retain_interrupted_transfer(envelope, entry, path, opened)
      # Windows may finalize mtime on close. If a scanner already holds
      # the file, keep the open ID for the next check in this session too.
      identity = installer_identity(path)
      return false unless identity && identity.first(2) == opened && identity[2].positive?
      partial = [entry["sha256"], staging_token(path, identity)]
      remember_installer(envelope, staged: entry["name"], path:, partial:)
      true
    rescue SystemCallError, IOError
      true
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
      paths = STAGING_NAMES.map { |name| File.join(@dir, name) }.reject { |path| staging_absent?(path) }
      return if paths.empty?
      obsolete = recorded_installers.select do |entry|
        # A locked withdrawn release may be newer than the replacement
        # installed from the other slot. Only the active stage needs it.
        !Release.newer?(entry["version"], @current) ||
          (entry["name"] != @staged && staging_candidate?(entry["name"]))
      end
      return if obsolete.empty?
      # One locked file must not keep every old release's receipt. Legacy
      # profiles without a file mapping still need a content check.
      jobs = paths.to_h do |path|
        package = @parts.dig(File.basename(path), "package")
        [path, package ? obsolete.select { |entry| entry["name"] == package } : obsolete]
      end
      @retiring_staging = jobs.values.flatten.map { |entry| entry["name"] }
      @staging_cleanup = Thread.new do
        pending = jobs.select { |path, entries| retire_staging(path, entries) == :retry }
        @retiring_staging = pending.values.flatten.map { |entry| entry["name"] }
      end
    end

    def staging_absent?(path)
      !File.lstat(path).file?
    rescue Errno::ENOENT
      true
    rescue SystemCallError, IOError
      false
    end

    def retire_staging(path, obsolete)
      identity = installer_identity(path)
      return unless identity
      obsolete.each do |entry|
        return :retry if @stopping
        case partial_download?(path, identity, entry) ? :partial : inspect_installer(path, entry)
        when :partial, :verified
          @lock.synchronize do
            return :retry if @stopping || installer_identity(path) != identity
            File.unlink(path)
          end
          return
        when :unreadable then return :retry
        end
      end
      nil
    rescue Release::Invalid
      nil # A directory or link is never ours to remove.
    rescue SystemCallError, IOError
      :retry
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

    # Count failed reads of the same file across short app sessions. At
    # the seventh failure the normal 60s doubling backoff reaches an hour.
    def wait_for_scanner?(path, identity, manual)
      name = File.basename(path)
      token = staging_token(path, identity)
      previous, count = @unreadable[name]
      count = 0 unless previous == token && count.is_a?(Integer) && count.between?(1, 7)
      @unreadable[name] = [token, [count + 1, 7].min]
      save_cleanup_receipts
      count < 6 && @lock_delay < 3600 && !(manual && count.positive?)
    end

    def remove_staging(path, identity)
      raise Release::Invalid unless installer_identity(path) == identity
      File.unlink(path)
    end

    def staging_path(entry, manual, retiring)
      # Check both names before spending bandwidth. An inaccessible
      # primary can coexist with a completed or interrupted fallback.
      vacant = nil
      replace = []
      waiting = false
      STAGING_NAMES.each do |name|
        path = File.join(@dir, name)
        stat = File.lstat(path)
        identity = identity_of(stat)
        if stat.nlink == 1 && !@parts.dig(name, "replace") && partial_download?(path, identity, entry)
          return [path, identity]
        end
        case inspect_installer(path, entry)
        when :verified then return [path, :verified]
        when :unreadable
          if wait_for_scanner?(path, identity, manual)
            # A withdrawn file can wait for cleanup while the replacement
            # uses the other slot. Still count retries if both are blocked.
            waiting = true unless retiring.include?(@parts.dig(name, "package"))
            next
          end
        end
        replace << [path, identity]
      rescue Errno::ENOENT
        vacant ||= path
      rescue Release::Invalid
        next
      rescue SystemCallError, IOError
        next # Even lstat can be blocked by a file's permissions.
      end
      raise Errno::EACCES if waiting
      replace.each do |path, identity|
        remove_staging(path, identity)
        return [path, nil]
      rescue SystemCallError, IOError
        next # A permanent read and delete denial must not block the other name.
      end
      [vacant || raise(Errno::EACCES), nil]
    end

    def transfer_installer(output, entry, manual)
      uri = URI("#{Release::BASE}/download/v#{entry["version"]}/#{entry["name"]}")
      fetch(uri, entry["bytes"], offset: output.pos) do |chunk, restart|
        raise Metered if !manual && @metered.call
        if restart
          output.rewind
          output.truncate(0)
        end
        output.write(chunk)
      end
      output.fsync
    end

    def stage_installer(envelope, entry, manual, retiring)
      path, resume = staging_path(entry, manual, retiring)
      return path if resume == :verified
      raise Metered if !manual && @metered.call
      offset = resume ? resume[2] : 0
      opened = previous = nil
      keep = false
      with_headroom(entry["bytes"] - offset) do
        File.open(path, resume ? "r+b" : "wbx", 0o600) do |output|
          stat = output.stat
          handle_id = staging_handle_id(stat)
          if resume
            raise Release::Invalid unless stat.nlink == 1 && handle_id == resume.first(2) &&
              stat.size == offset && stat.mtime == resume.last && installer_identity(path) == resume
            output.seek(offset)
          end
          opened = handle_id
          previous = record_transfer(envelope, entry, path, opened)
          transfer_installer(output, entry, manual)
        end
      rescue Interrupted, RequestFailed, *NETWORK_ERRORS
        keep = retain_interrupted_transfer(envelope, entry, path, opened) if opened
        raise
      rescue *DownloadSpace::FULL
        # A capacity error reopening a partial says nothing about its
        # readability. Leave the offset and scanner retry count intact.
        raise
      rescue SystemCallError, IOError, Release::Invalid => error
        # Keep the prefix through temporary locks, including across restarts.
        # Use the same repair policy as for unreadable complete downloads.
        if resume && !opened && (error.is_a?(Release::Invalid) || !wait_for_scanner?(path, resume, manual))
          # Still recognize the prefix for cleanup if removal is blocked
          # and the next download uses the other staging name.
          @parts.fetch(File.basename(path))["replace"] = true
          save_cleanup_receipts
        end
        raise
      end
      # A scanner can open a completed download before its first read.
      # Retain it for verification on retry, never for unchecked use.
      begin
        verify_package(path, entry)
      rescue SystemCallError, IOError
        keep = true
        remember_installer(envelope, staged: entry["name"], path:)
        raise
      end
      keep = true
      path
    ensure
      if opened && !keep
        begin
          File.unlink(path) if installer_identity(path)&.first(2) == opened
          @installers, @staged, @parts = previous if previous
          save_cleanup_receipts
        rescue SystemCallError, IOError, Release::Invalid
          # It may have been replaced or temporarily locked.
        end
      end
    end

    def download(envelope, entry, manual, retiring)
      FileUtils.mkdir_p(@dir, mode: 0o700)
      package = File.join(@dir, entry["name"])
      existing = installer_identity(package)
      status = inspect_installer(package, entry) if existing
      reuse = status == :verified
      # A Windows scanner can block the final rename. Verify any staged
      # download against this check's signed manifest before using it.
      staged = stage_installer(envelope, entry, manual, retiring) unless reuse
      # Record the new package before publishing it. A crash on either
      # side of the receipt rename is recoverable on the next launch.
      remember_installer(envelope, staged: entry["name"], path: staged)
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
      finish_staging(staged, reused: reuse ? entry : nil)
      cleanup_installers { |name| name != entry["name"] }
      @pending = entry
      @status = pending_status
    ensure
      FileUtils.rm_f(staged) if published
      FileUtils.rm_f(receipt + ".part") if package
      check_preserved_files
    end

    def fetch(uri, limit, offset: 0)
      # A socket can fail with the same errno as a local file (e.g. a
      # firewall denying access). Keep write failures on the disk path.
      writing = false
      request_download(uri, limit, 4, offset) do |chunk, restart|
        writing = true
        yield chunk, restart
        writing = false
      end
    rescue OpenSSL::SSL::SSLError => error
      # Keep the ordinary hourly retry for certificate failures. A
      # truncated TLS stream still gets the transport reconnect policy.
      raise unless error.message.include?("certificate verify failed")
      raise RequestFailed, error.message
    rescue SystemCallError, IOError => error
      raise if writing
      raise SocketError, error.message
    end

    def request_download(uri, limit, redirects, offset, &write)
      raise Interrupted if @stopping || !@online.call
      raise Release::Invalid unless uri.is_a?(URI::HTTPS) && !uri.userinfo && HOSTS.include?(uri.host) && uri.port == 443
      target = nil
      Net::HTTP.start(uri.host, uri.port, **Device.https, max_retries: 0, ignore_eof: false,
                      open_timeout: 4, read_timeout: 10) do |http|
        raise Interrupted if @stopping || !@online.call
        request = Net::HTTP::Get.new(uri, "Accept-Encoding" => "identity")
        request["Range"] = "bytes=#{offset}-" if offset.positive?
        http.request(request) do |response|
          if response.is_a?(Net::HTTPRedirection) && redirects.positive? && response["Location"]
            target = uri + response["Location"]
          else
            read_download(response, limit, offset, &write)
          end
        end
      end
      request_download(target, limit, redirects - 1, offset, &write) if target
    end

    def read_download(response, limit, offset)
      if response.code == "200"
        restart = offset.positive?
      elsif response.code == "206"
        raise Release::Invalid unless offset.positive? && response["Content-Range"] == "bytes #{offset}-#{limit - 1}/#{limit}"
        limit -= offset
      else
        # No replacement bytes were received. Keep any usable prefix.
        raise RequestFailed
      end
      response.read_body do |chunk|
        raise Interrupted if @stopping || !@online.call
        limit -= chunk.bytesize
        raise Release::Invalid if limit.negative?
        yield chunk, restart
        restart = false
      end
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
