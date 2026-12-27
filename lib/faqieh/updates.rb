require "fileutils"
require "open3"
require "securerandom"
require "net/http"
require_relative "release"
require_relative "device"

module Faqieh
  class Updates
    Interrupted = Class.new(StandardError)
    HOSTS = %w[github.com release-assets.githubusercontent.com objects.githubusercontent.com].freeze
    KEY = File.expand_path("../../update.pem", __dir__)
    FOLDER_ISSUES = [:installation_files, :inspection_failed, :installation_backup].freeze

    def self.platform
      return "windows-x86_64" if Gem.win_platform?
      return RUBY_PLATFORM.include?("arm64") ? "macos-arm64" : "macos-x86_64" if RUBY_PLATFORM.include?("darwin")
      "apt"
    end

    def initialize(profile, online:, platform: Updates.platform, current: ENV.fetch("WERB_VERSION", "0.0.1"), key: nil)
      @profile, @online, @platform, @current = profile, online, platform, current
      @key = key || (OpenSSL::PKey.read(File.read(KEY)) if File.file?(KEY))
      @dir = File.join(profile.directory, "updates")
      @startup = ENV.delete("FAQIEH_UPDATE_START")
      @lock = Mutex.new
      @status = @platform == "apt" ? :apt : @key ? :current : :development
      @retry_at = 0
      clear_window_requests if @platform.start_with?("windows")
      if @key && @platform != "apt"
        @installers = cleanup_receipts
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
        return if !manual && (now < @retry_at || now - @profile.get("updates_at").to_i < 86_400)
        @status = :checking
        @thread = Thread.new { check(retry_verification) }
      end
    end

    def stop
      @stopping = true
      @thread&.join
    end

    # The native updater retains the previous installation until the new
    # web view has launched, loaded boot.js and read the local app state.
    def confirm_start
      @lock.synchronize do
        return unless @startup
        if /\A[0-9a-f]{32}\z/.match?(@startup)
          File.write(File.join(@profile.directory, "tmp", "started-#{@startup}"), "")
          clear_receipt(@installed_package) if @installed_package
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

    def install
      @lock.synchronize do
        return if @status == :installing
        return if @status == :checking
        if @status == :verification_failed
          package = load_pending
          return if [:current, :move_app, :reinstall].include?(@status)
        end
        raise Release::Invalid unless [:ready, :install_failed, *FOLDER_ISSUES].include?(@status) && @pending
        package ||= verified_package
        # Keep the window open and the verified package available for retry.
        # The updater checks again after the window and server have stopped.
        if (@blocked = installation_issue)
          @profile.set("install_target", nil)
          @status = @blocked
          return
        end
        @profile.set("install_target", @pending["version"])
        begin
          launch(package, @pending)
        rescue Release::Invalid, SystemCallError, IOError, KeyError, ArgumentError
          # A launch failure says nothing about the package. Allow an
          # offline retry, which will verify the installer again.
          @profile.set("install_target", nil)
          @status = :install_failed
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

    def verify_package(path, entry) = Release.verify!(path, entry, @key)

    def verified_package
      # Even if the receipt disappeared we still have the name from the
      # signed manifest that supplied the current action.
      package = File.join(@dir, @pending.fetch("name"))
      entry = read_receipt
      raise Release::Invalid unless @pending == entry && Release.newer?(entry["version"], @current)
      verify_package(package, entry)
      package
    rescue Release::Invalid, Errno::ENOENT, KeyError, ArgumentError
      discard_pending(package)
      raise Release::Invalid
    rescue SystemCallError, IOError
      # A scanner can temporarily hold the receipt or the installer. Leave
      # the current action available. Every retry verifies both again.
      raise Release::Invalid
    end

    def discard_pending(package)
      @pending = @blocked = nil
      @status = :error
      clear_receipt(package)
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
      @profile.set("install_target", nil) if install_target
    rescue SQLite3::Exception
      nil
    end

    def load_pending
      entry = read_receipt { |envelope| remember_installer(envelope) }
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
        clear_receipt(package)
        @status = :current
      end
    rescue Errno::ENOENT
      if package || @status == :verification_failed
        discard_pending(package)
      else
        cleanup_installers
        @status = :current if @status == :checking
      end
    rescue Release::Invalid
      discard_pending(package)
    rescue SystemCallError, IOError
      @status = :verification_failed
    end

    def clear_receipt(package)
      clear_target
      # Only a verified manifest can supply a package name for cleanup.
      FileUtils.rm_f([receipt, package].compact)
      cleanup_installers
    end

    def check(retry_verification)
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
          download(envelope, entry)
        elsif retry_verification
          load_pending
        else
          @status = @pending ? pending_status : :current
        end
      end
      @profile.set("updates_at", Time.now.to_i)
    rescue SQLite3::Exception
      # A failed timestamp write after publication must not hide the update.
      @status = retry_verification ? :verification_failed : :error if @status == :checking
      @retry_at = Time.now.to_i + 3600
    rescue Interrupted
      @status = retry_verification ? :verification_failed : :current
      @status = pending_status if @pending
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
      # Earlier profiles stored a single signed envelope.
      saved.start_with?("[") ? JSON.parse(saved).grep(String) : [saved]
    rescue SQLite3::Exception, JSON::ParserError
      []
    end

    def save_cleanup_receipts
      @profile.set("update_cleanup", @installers.empty? ? nil : JSON.generate(@installers))
    rescue SQLite3::Exception
      # Cleanup is best effort. The on-disk receipt survives a full profile.
    end

    def remember_installer(envelope)
      return if @installers.include?(envelope)
      @installers << envelope
      save_cleanup_receipts
    end

    def cleanup_installers
      removed = @installers.reject! do |envelope|
        entry = Release.read(envelope, @key, @platform)
        cleanup_duplicates(entry)
        next false if block_given? && !yield(entry["name"])
        file = File.join(@dir, entry["name"])
        next true unless File.lstat(file).file?
        verify_package(file, entry)
        File.unlink(file)
        true
      rescue Errno::ENOENT, Release::Invalid
        true # Gone or replaced. Never delete unrelated bytes.
      rescue SystemCallError, IOError
        false # A scanner may still hold the file. Retry on the next launch.
      end
      save_cleanup_receipts if removed
    end

    def check_preserved_files
      @preserved = Dir.glob("*.unverified-*", base: @dir).any? { it.match?(/\.unverified-[0-9a-f]{24}\z/) }
    rescue SystemCallError
      # An inaccessible folder must not block startup.
    end

    # A temporarily unreadable file can be a complete second copy. Retry
    # verification after it was moved aside and on later launches. Leave
    # unknown bytes intact and tell the reader where to find them.
    def cleanup_duplicates(entry)
      Dir.glob("#{entry['name']}.unverified-*", base: @dir) do |name|
        next unless name.match?(/\.unverified-[0-9a-f]{24}\z/)
        path = File.join(@dir, name)
        identity = installer_identity(path)
        next unless identity
        verify_package(path, entry)
        File.unlink(path) if installer_identity(path) == identity
      rescue Release::Invalid, Errno::ENOENT
        next
      end
    end

    def publish_receipt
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

    def reuse_installer?(package, entry)
      verify_package(package, entry)
      true
    rescue Release::Invalid, SystemCallError, IOError
      # Publication preserves an unreadable regular file, even if its
      # original receipt is no longer available.
      false
    end

    def stage(path)
      FileUtils.rm_f(path)
      File.open(path, "wbx", 0o600) do |output|
        yield output
        output.fsync
      end
    end

    def download(envelope, entry)
      FileUtils.mkdir_p(@dir, mode: 0o700)
      package = File.join(@dir, entry["name"])
      existing = installer_identity(package)
      reuse = existing && reuse_installer?(package, entry)
      unless reuse
        uri = URI("#{Release::BASE}/download/v#{entry["version"]}/#{entry["name"]}")
        stage(package + ".part") do |output|
          fetch(uri, entry["bytes"]) { |chunk| output.write(chunk) }
        end
        Release.verify!(package + ".part", entry, @key)
      end
      stage(receipt + ".part") { |output| output.write(envelope) }
      # Record the new package before publishing it. A crash on either
      # side of the receipt rename is recoverable on the next launch.
      remember_installer(envelope)
      raise Release::Invalid unless installer_identity(package) == existing
      unless reuse
        # A power loss can leave an incomplete installer without a receipt.
        # Keep unrecognized bytes under a separate, non-executable name.
        File.rename(package, "#{package}.unverified-#{SecureRandom.hex(12)}") if existing
        Device.publish_file(package + ".part", package)
        sync_folder
      end
      begin
        publish_receipt
      rescue SystemCallError, IOError
        # Do not discard a same-version installer named by a locked receipt.
        cleanup_installers { |name| name == entry["name"] } unless existing
        raise
      end
      cleanup_installers { |name| name != entry["name"] }
      @pending = entry
      @status = pending_status
    ensure
      FileUtils.rm_f([package + ".part", receipt + ".part"]) if package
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
