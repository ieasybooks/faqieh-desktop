require "bundler/setup"
require "tmpdir"
require "timeout"
require_relative "sign"
require_relative "../lib/faqieh/database"
require_relative "../lib/faqieh/updates"

# Hosted runners only. Install a disposable public key and a click driver
# in test copies, never in the distributable installer or disk image.
module WindowUpgrade
  module_function

  CURRENT = "0.0.1"
  NEXT_VERSION = "0.0.2"

  def prepare(root, version, key, identifier)
    config = File.join(root, "desktop.conf")
    settings = File.read(config)
    raise "Missing version" unless settings.sub!(/^version=.*$/, "version=#{version}")
    raise "Missing identifier" unless settings.sub!(/^identifier=.*$/, "identifier=#{identifier}")
    File.write(config, settings)
    app = File.join(root, "app")
    File.write(File.join(app, "update.pem"), key.public_to_pem)
    # Observe the version and status that the real web view reads. The
    # replacement and the rolled-back app must each boot their own server.
    File.open(File.join(app, "lib/faqieh/updates.rb"), "a") do |file|
      file.write(<<~'CODE')

        module TrialStartup
          def confirm_start
            super
            File.write(File.join(@profile.directory, "trial-#{@current}-#{state[:status]}"), ENV.fetch("FAQIEH_WINDOW_PID"))
          end
        end
        Faqieh::Updates.prepend(TrialStartup)
      CODE
    end
    return unless version == CURRENT
    File.open(File.join(app, "public/desktop.js"), "a") do |file|
      file.write(<<~'JS')

        const driver = setInterval(() => {
          const button = document.querySelector('#desktop-update[data-status="ready"] [data-install-update]');
          if (!button) return;
          clearInterval(driver);
          button.click();
        }, 200);
      JS
    end
  end

  def exercise(executable, data, installer, key, rollback: false)
    platform = Faqieh::Updates.platform
    folder = File.join(data, "updates")
    FileUtils.mkdir_p(folder)
    Faqieh::Release.files(NEXT_VERSION).each do |name, file|
      path = File.join(folder, file)
      name == platform ? FileUtils.cp(installer, path) : File.write(path, "unused")
    end
    File.write(File.join(folder, "verified.json"), Sign.envelope(folder, NEXT_VERSION, key))
    profile = Faqieh::Profile.new(data)
    profile.set("offline", "1")
    profile.set("install_target", nil)
    check_windows_refusal(File.dirname(executable), profile, key) if Gem.win_platform? && rollback
    profile.close
    ready = File.join(data, "trial-#{CURRENT}-ready")
    expected = File.join(data, rollback ? "trial-#{CURRENT}-install_failed" : "trial-#{NEXT_VERSION}-current")
    FileUtils.rm_f([ready, expected])
    env = {"FAQIEH_SITE"=>"https://offline.localhost", "WERB_QUIT_AFTER"=>"40"}
    pid = Bundler.with_unbundled_env { Process.spawn(env, executable, chdir: File.dirname(executable)) }
    # Require the helper to close the running app before its safety timer.
    Timeout.timeout(35, Timeout::Error, "The original window did not close before automatic exit") do
      sleep 0.1 until File.size?(ready)
      Timeout.timeout(20, Timeout::Error, "The update helper did not close the window") do
        sleep 0.1 until Process.wait(pid, Process::WNOHANG)
      end
    end
    Timeout.timeout(180) { sleep 0.2 until File.size?(expected) }
    relaunched = Integer(File.read(expected))
    raise "Expected a different native window" if pid == relaunched
    raise "Receipt state disagrees with relaunch" unless File.file?(File.join(folder, "verified.json")) == rollback
    puts "Running window update passed: #{File.basename(expected)}"
    # The Mac relaunch comes from Launch Services, without WERB_QUIT_AFTER.
    Process.kill("TERM", relaunched) if RUBY_PLATFORM.include?("darwin")
  end

  # Pair the actual installed helper with the verified test package. After
  # removing the extra file, the window must still be able to use that package.
  def check_windows_refusal(root, profile, key)
    previous = ENV["WERB_ROOT"]
    ENV["WERB_ROOT"] = root
    file = File.join(root, "personal.txt")
    File.write(file, "keep", mode: "wx")
    updates = with_locked_helper(root, profile) do
      Faqieh::Updates.new(profile, online: -> { false }, current: CURRENT, key:)
    end
    updates.install
    raise "Wrong update refusal" unless updates.state[:status] == :installation_files
    raise "Blocked update requested a restart" if profile.get("install_target")
    raise "Blocked update removed data" unless File.read(file) == "keep"
    File.delete(file)
  ensure
    ENV["WERB_ROOT"] = previous
  end

  # A previous updater may still be displaying a notice when the next
  # window starts. Hold its executable without delete sharing during cleanup.
  def with_locked_helper(root, profile)
    folder = File.join(profile.directory, "tmp")
    FileUtils.mkdir_p(folder)
    helper = File.join(folder, "update-123-456.789.exe")
    FileUtils.cp(File.join(root, "app", "runtime", "FaqiehUpdate.exe"), helper)
    script = <<~'POWERSHELL'
      $ErrorActionPreference = 'Stop'
      $lock = [IO.File]::OpenRead($env:FAQIEH_HELD_HELPER)
      try {
        [Console]::WriteLine('locked')
        [void][Console]::ReadLine()
      } finally { $lock.Dispose() }
    POWERSHELL
    command = [{"FAQIEH_HELD_HELPER" => helper}, "pwsh", "-NoProfile", "-NonInteractive", "-Command", script]
    IO.popen(command, "r+") do |io|
      raise "Could not hold the updater" unless io.gets&.strip == "locked"
      result = yield
      raise "Removed the active updater" unless File.file?(helper)
      result
    ensure
      io.close_write
    end
  end

  def windows(root, partial)
    require "werb"
    require "werb/setup"
    identifier = "com.faqieh.desktop.online"
    data = File.join(ENV.fetch("LOCALAPPDATA"), identifier)
    executable = File.join(root, "Faqieh.exe")
    key = OpenSSL::PKey.generate_key("ED25519")
    prepare(root, CURRENT, key, identifier)
    exercise(executable, data, partial, key, rollback: true)
    yield
    Dir.mktmpdir do |stage|
      next_root = File.join(stage, "Faqieh")
      FileUtils.cp_r(File.expand_path("build/windows-x86_64/Faqieh"), next_root)
      prepare(next_root, NEXT_VERSION, key, identifier)
      config = Data.define(:name, :version, :publisher).new("Faqieh", NEXT_VERSION, "Faqieh")
      setup = Werb::Setup.write(next_root, File.join(stage, "next.exe"), config)
      exercise(executable, data, setup, key)
      yield
    end
    raise "Leftover installation" unless Dir["#{root}.{previous,incomplete,setup,old}-*"].empty?
  end

  def macos
    require "werb"
    require_relative "macos"
    identifier = "com.faqieh.trial.#{SecureRandom.hex(6)}"
    data = File.join(Dir.home, "Library/Application Support", identifier)
    raise "Trial already exists" if File.exist?(data)
    key = OpenSSL::PKey.generate_key("ED25519")
    Dir.mktmpdir("running-", File.expand_path("build")) do |dir|
      stage = File.realpath(dir)
      current = File.join(stage, "Faqieh.app")
      candidate = File.join(stage, "next", "Faqieh.app")
      FileUtils.mkdir_p(File.dirname(candidate))
      dmg = File.join(stage, "candidate.dmg")
      [[current, CURRENT], [candidate, NEXT_VERSION]].each do |app, version|
        MacOS.run("ditto", "build/#{Werb.platform}/Faqieh.app", app)
        prepare("#{app}/Contents/Resources", version, key, identifier)
        {"CFBundleIdentifier"=>identifier, "CFBundleVersion"=>version, "CFBundleShortVersionString"=>version}.each do |name, value|
          MacOS.run("/usr/libexec/PlistBuddy", "-c", "Set :#{name} #{value}", "#{app}/Contents/Info.plist")
        end
        MacOS.framework(app, key)
        MacOS.sign(app, nil)
      end
      MacOS.disk_image(candidate, dmg)
      FileUtils.remove_entry(File.dirname(candidate))
      exercise("#{current}/Contents/MacOS/Faqieh", data, dmg, key)
    end
  end
end
