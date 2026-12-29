require "digest"
require "fileutils"
require "socket"
require "tmpdir"

# Setup registers Start menu shortcuts and an uninstall entry. Only exercise
# it on a fresh hosted runner, never over a developer's installation or data.
abort "Expected a disposable Windows runner" unless Gem.win_platform? &&
  ENV["GITHUB_ACTIONS"] == "true" && ENV["RUNNER_ENVIRONMENT"] == "github-hosted"
# Surface retained folders as an immediate failure even when no one can
# acknowledge the updater's notice on the hosted runner.
ENV["FAQIEH_UPDATE_UNATTENDED"] = "1"
home = ENV.fetch("LOCALAPPDATA")
root = File.join(home, "Programs", "Faqieh")
abort "Existing Faqieh installation" if File.exist?(root) || File.exist?(File.join(home, "com.faqieh.desktop.online"))

version = ENV.fetch("FAQIEH_VERSION")
setup = File.expand_path("dist/Faqieh-#{version}-windows-x86_64-setup.exe").tr("/", "\\")
system(setup, "--silent", exception: true)
config = File.join(root, "desktop.conf")
icon = File.join(root, "icon.ico")
raise "Missing Windows icon" unless FileUtils.compare_file(icon, "packaging/icon.ico")

# Hold one installed file open without delete sharing throughout cleanup.
# Check the guard after the parent exits, while cmd.exe is still running.
locked_uninstall = <<~'POWERSHELL'
  $ErrorActionPreference = 'Stop'
  $root = $env:FAQIEH_TEST_ROOT
  $lock = [IO.File]::OpenRead((Join-Path $root 'icon.ico'))
  try {
    $removal = Start-Process -PassThru -FilePath (Join-Path $root 'Faqieh.exe') -ArgumentList '--uninstall','--silent'
    if (!$removal.WaitForExit(15000) -or $removal.ExitCode -ne 0) { throw 'Uninstall did not start' }
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    $guard = $null
    while ([Threading.Mutex]::TryOpenExisting('Local\FaqiehCleanup', [ref]$guard)) {
      $guard.Dispose()
      if ([DateTime]::UtcNow -ge $deadline) { throw 'Cleanup did not exit' }
      Start-Sleep -Milliseconds 100
    }
    if (Test-Path (Join-Path $root 'desktop.conf')) { throw 'Uninstall did not run' }
    if (!(Test-Path (Join-Path $root 'installed.txt'))) { throw 'Uninstall lost the marker while locked' }
  } finally {
    $lock.Dispose()
  }
POWERSHELL
system({"FAQIEH_TEST_ROOT"=>root}, "pwsh", "-NoProfile", "-NonInteractive",
       "-Command", locked_uninstall, exception: true)
system(setup, "--silent", exception: true)
raise "Reinstall lost the icon" unless FileUtils.compare_file(icon, "packaging/icon.ico")
raise "Wrong installed version" unless File.readlines(config, chomp: true).include?("version=#{version}")
system(RbConfig.ruby, "packaging/test_runtime.rb", root, exception: true)

# WebView2 150+ ignores WEBVIEW2_* environment overrides on elevated hosts
# (MicrosoftEdge/WebView2Feedback#5640). This runner is disposable. Limit
# each setting to the test executable and remove it before updater tests.
def webview_setting(name, value)
  reg = File.join(ENV.fetch("SystemRoot"), "System32", "reg.exe")
  key = "HKLM\\Software\\Policies\\Microsoft\\Edge\\WebView2\\#{name}"
  target = [key, "/v", "Faqieh.exe"]
  if system(reg, "query", *target, out: File::NULL, err: File::NULL)
    raise "Existing WebView2 setting for Faqieh.exe: #{name}"
  end
  system(reg, "add", *target, "/t", "REG_SZ", "/d", value, in: File::NULL, exception: true)
  begin
    yield
  ensure
    system(reg, "delete", *target, "/f", exception: true)
  end
end

port = TCPServer.open("127.0.0.1", 0) { it.addr[1] }
cache = File.join(ENV.fetch("RUNNER_TEMP"), "WebView2-#{port}").tr("/", "\\")
flags = "--disable-audio-output --remote-debugging-port=#{port}"
# Still exercise rollback and replacement if playback fails. Both are required.
played = webview_setting("UserDataFolder", cache) do
  webview_setting("AdditionalBrowserArguments", flags) do
    system({"FAQIEH_TEST_INPUT_PORT"=>port.to_s}, RbConfig.ruby,
           "packaging/test_runtime.rb", root, File.join(root, "Faqieh.exe"))
  end
end

# Model an installer with only part of the runtime in its archive.
def incomplete_setup(setup)
  path = File.join(ENV.fetch("RUNNER_TEMP"), "partial-setup.exe")
  FileUtils.cp(setup, path)
  Dir.mktmpdir do |dir|
    Dir.mkdir(File.join(dir, "runtime"))
    File.write(File.join(dir, "runtime", "partial"), "incomplete")
    system("tar.exe", "-a", "-cf", "partial.zip", "runtime", chdir: dir, exception: true)
    archive = File.binread(File.join(dir, "partial.zip"))
    File.open(path, "r+b") do |file|
      file.seek(-4096, IO::SEEK_END)
      list = file.read(4096)
      runtime = list.match(/^folder=runtime\.zip\|(\d+)\|(\d+)$/) || raise("Missing runtime archive")
      raise "Unexpected archive size" unless archive.bytesize < runtime[2].to_i
      file.seek(runtime[1].to_i)
      file.write(archive)
      list.sub!(runtime[0], "folder=runtime.zip|#{runtime[1]}|#{archive.bytesize}")
      file.seek(-4096, IO::SEEK_END)
      file.write(list.ljust(4096, "\0"))
    end
  end
  path
end

# The real helper runs outside the directory it replaces.
helper = File.join(ENV.fetch("RUNNER_TEMP"), "FaqiehUpdate.exe")
installed_helper = File.join(root, "app/runtime/FaqiehUpdate.exe")
FileUtils.cp(installed_helper, helper)
server = File.join(root, "app", "server.rb")
File.open(server, "a") { it.puts "\n# Previous build" }
original = Digest::SHA256.file(server).hexdigest
previous_build = -> { Digest::SHA256.file(server).hexdigest == original }
digest = Digest::SHA256.file(setup).hexdigest
env = {"WERB_QUIT_AFTER"=>"15", "FAQIEH_SITE"=>"https://offline.localhost"}
wait_for_exit = <<~'POWERSHELL'
  function Wait-FaqiehExit {
    $root = [IO.Path]::GetFullPath($env:FAQIEH_TEST_ROOT) + '\'
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    while ($true) {
      $running = Get-Process -Name Faqieh,werb-serve,ruby,rubyw -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) }
      if (!$running) { return }
      if ([DateTime]::UtcNow -ge $deadline) { throw "Faqieh did not exit after the update test" }
      Start-Sleep -Milliseconds 250
    }
  }
  Wait-FaqiehExit
POWERSHELL
partial = incomplete_setup(setup)
def expect_exit(code, *command)
  system(*command)
  raise "Updater kept installation folders" if $?.exitstatus == 10
  raise "Expected exit #{code} from #{command.inspect}, got #{$?.inspect}" unless $?.exitstatus == code
end

Dir.mktmpdir do |dir|
  link = File.join(dir, "Linked Faqieh")
  target = File.join(dir, "Original")
  Dir.mkdir(target)
  File.write(File.join(target, "notes.txt"), "keep")
  junction = <<~'POWERSHELL'
    $ErrorActionPreference = 'Stop'
    New-Item -ItemType Junction -Path $env:FAQIEH_TEST_LINK -Target $env:FAQIEH_TEST_ROOT | Out-Null
  POWERSHELL
  system({"FAQIEH_TEST_LINK"=>link, "FAQIEH_TEST_ROOT"=>target}, "pwsh", "-NoProfile", "-NonInteractive",
         "-Command", junction, exception: true)
  begin
    expect_exit(9, helper, "--check-installation", link)
    expect_exit(9, helper, "--check-uninstall", link)
  ensure
    # Remove just the junction before the temporary directory is cleaned.
    Dir.rmdir(link)
  end
  raise "Junction check disturbed the target" unless File.read(File.join(target, "notes.txt")) == "keep"
end

expect_exit(1, partial, "--silent")
raise "Leftover staging folder" unless Dir["#{root}.{setup,old}-*"].empty?
raise "Partial reinstall damaged the original" unless previous_build.call && File.file?(File.join(root, "runtime/bin/ruby.exe"))
uninstall_command = [File.join(root, "Faqieh.exe"), "--uninstall", "--silent"]
# Without the helper, uninstall must explain how to repair the app and
# preserve it. A personal-files refusal has a different recovery path.
File.rename(installed_helper, "#{installed_helper}.missing")
begin
  expect_exit(8, *uninstall_command)
  raise "Missing helper caused a partial uninstall" unless previous_build.call && File.file?(config)
ensure
  File.rename("#{installed_helper}.missing", installed_helper)
end
inventory = File.join(root, "installed.txt")
File.rename(inventory, "#{inventory}.original")
begin
  # A complete installation without its file list can be kept as a
  # backup only with confirmation in interactive Setup.
  expect_exit(9, helper, "--check-installation", root)
  expect_exit(9, *uninstall_command)
  expect_exit(9, setup, "--silent")
  raise "An unconfirmed repair disturbed the installation" unless previous_build.call && File.file?(config)
  Dir.mkdir(inventory)
  expect_exit(8, helper, "--check-installation", root)
  expect_exit(8, setup, "--silent")
  expect_exit(8, env, helper, root, setup, version, digest, "2147483647", "2147483647")
  raise "Inspection failure disturbed the installation" unless previous_build.call
ensure
  Dir.rmdir(inventory) if File.directory?(inventory)
  File.rename("#{inventory}.original", inventory)
end
system({"FAQIEH_TEST_ROOT"=>root}, "pwsh", "-NoProfile", "-NonInteractive",
       "-Command", wait_for_exit, exception: true)
personal = File.join(root, "notes.txt")
File.write(personal, "keep")
expect_exit(7, helper, "--check-installation", root)
system(helper, "--check-uninstall", root, exception: true)
File.delete(personal)
library = File.join(root, "app", "nested", "Faqieh Library")
FileUtils.mkdir_p(library)
catalog = File.join(library, "library.sqlite3")
File.write(catalog, "keep")
expect_exit(7, setup, "--silent")
expect_exit(7, *uninstall_command)
expect_exit(7, env, helper, root, setup, version, digest, "2147483647", "2147483647")
system({"FAQIEH_TEST_ROOT"=>root}, "pwsh", "-NoProfile", "-NonInteractive",
       "-Command", wait_for_exit, exception: true)
raise "Setup disturbed the library" unless File.read(catalog) == "keep" && previous_build.call
File.delete(catalog)
source = File.join(library, "library.source")
File.write(source, "keep")
expect_exit(7, helper, "--check-installation", root)
expect_exit(7, helper, "--check-uninstall", root)
File.delete(source)
Dir.rmdir(library)
Dir.rmdir(File.dirname(library))
system(helper, "--check-installation", root, exception: true)
[[setup, version, "0" * 64, 3], [setup, "0.0.0", digest, 5],
 [partial, version, Digest::SHA256.file(partial).hexdigest, 5], [setup, version, digest, 0]].each do |path, expected, checksum, code|
  expect_exit(code, env, helper, root, path, expected, checksum, "2147483647", "2147483647")
  raise "Unexpected rollback" unless previous_build.call == (code != 0)
  raise "Damaged installation" unless File.readlines(config, chomp: true).include?("version=#{version}")
  raise "Lost runtime" unless File.file?(File.join(root, "runtime/bin/ruby.exe"))
  raise "Leftover installation" unless Dir["#{root}.{previous,incomplete,setup,old}-*"].empty?
  puts "Windows installer verification passed (exit #{code})"
  # The helper relaunches the app after both rollback and replacement.
  next if code == 3
  system({"FAQIEH_TEST_ROOT"=>root}, "pwsh", "-NoProfile", "-NonInteractive",
         "-Command", wait_for_exit, exception: true)
end
system(RbConfig.ruby, "packaging/test_runtime.rb", root, exception: true)
abort "Windows playback verification failed" unless played
unless ENV["FAQIEH_PUBLISH"] == "true"
  require_relative "test_update"
  WindowUpgrade.windows(root, partial) do
    system({"FAQIEH_TEST_ROOT"=>root}, "pwsh", "-NoProfile", "-NonInteractive",
           "-Command", wait_for_exit, exception: true)
  end
end

# The locked-file case alone would also pass if the inventory were always
# retained. Verify the normal uninstall after the last real replacement.
uninstall = wait_for_exit + <<~'POWERSHELL'
  $ErrorActionPreference = 'Stop'
  $root = $env:FAQIEH_TEST_ROOT
  $paths = @(
    $root
    (Join-Path $root 'installed.txt')
    (Join-Path $root 'desktop.conf')
    (Join-Path $root 'app\server.rb')
    (Join-Path $root 'runtime\bin\ruby.exe')
    (Join-Path ([Environment]::GetFolderPath('Programs')) 'Faqieh.lnk')
    (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'Faqieh.lnk')
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Faqieh'
  )
  foreach ($path in $paths) {
    if (!(Test-Path -LiteralPath $path)) { throw "Missing before uninstall: $path" }
  }
  $exe = Join-Path $root 'Faqieh.exe'
  foreach ($operation in @('Local\FaqiehSetup','Local\FaqiehUpdate','Local\FaqiehCleanup')) {
    $guard = [Threading.Mutex]::new($false, $operation)
    # The cleanup mutex has a live handle but no owning thread.
    $owned = $operation -ne 'Local\FaqiehCleanup'
    if ($owned -and !$guard.WaitOne(0)) { throw "Unexpected active operation: $operation" }
    try {
      $attempt = Start-Process -Wait -PassThru -FilePath $exe -ArgumentList '--uninstall','--silent'
      if ($attempt.ExitCode -ne 1) { throw "Uninstall did not refuse $operation" }
      $attempt = Start-Process -Wait -PassThru -FilePath $env:FAQIEH_TEST_SETUP -ArgumentList '--silent'
      if ($attempt.ExitCode -ne 1) { throw "Setup did not refuse $operation" }
      if ($operation -ne 'Local\FaqiehSetup') {
        # An invalid root would return 2 if the helper entered Apply.
        $attempt = Start-Process -Wait -PassThru -FilePath $env:FAQIEH_TEST_HELPER -ArgumentList 'invalid','unused','0','0','0','0'
        if ($attempt.ExitCode -ne 4) { throw "Updater did not refuse $operation" }
      }
      foreach ($path in $paths) {
        if (!(Test-Path -LiteralPath $path)) { throw "Removed during ${operation}: $path" }
      }
    } finally {
      if ($owned) { $guard.ReleaseMutex() }
      $guard.Dispose()
    }
  }
  $window = Start-Process -FilePath $exe -PassThru
  $deadline = [DateTime]::UtcNow.AddSeconds(15)
  $mutex = $null
  while (![Threading.Mutex]::TryOpenExisting('Local\FaqiehWindow', [ref]$mutex)) {
    if ($window.HasExited -or [DateTime]::UtcNow -ge $deadline) { throw 'Missing Faqieh window mutex' }
    Start-Sleep -Milliseconds 100
  }
  $mutex.Dispose()
  $attempt = Start-Process -Wait -PassThru -FilePath $exe -ArgumentList '--uninstall','--silent'
  if ($attempt.ExitCode -ne 1 -or $window.HasExited) { throw 'Uninstall did not refuse an open app' }
  foreach ($path in $paths) {
    if (!(Test-Path -LiteralPath $path)) { throw "Removed while running: $path" }
  }
  if (!$window.WaitForExit(45000)) { throw 'Faqieh did not exit before uninstall' }
  Wait-FaqiehExit
  # Uninstall keeps top-level personal files. Setup should explain what to
  # move, then recover from the empty directory without an inventory.
  $notes = Join-Path $root 'notes.txt'
  [IO.File]::WriteAllText($notes, 'keep')
  Start-Process -Wait -FilePath $exe -ArgumentList '--uninstall','--silent'
  if (Test-Path (Join-Path $root 'installed.txt')) { throw 'Uninstall left its inventory' }
  $attempt = Start-Process -Wait -PassThru -FilePath $env:FAQIEH_TEST_SETUP -ArgumentList '--silent'
  if ($attempt.ExitCode -ne 7 -or [IO.File]::ReadAllText($notes) -ne 'keep') { throw 'Wrong reinstall refusal' }
  Remove-Item -LiteralPath $notes
  $attempt = Start-Process -Wait -PassThru -FilePath $env:FAQIEH_TEST_SETUP -ArgumentList '--silent'
  if ($attempt.ExitCode -ne 0 -or !(Test-Path $exe)) { throw 'Empty folder blocked reinstall' }
  Start-Process -Wait -FilePath $exe -ArgumentList '--uninstall','--silent'
  foreach ($path in $paths) {
    if (Test-Path -LiteralPath $path) { throw "Left after uninstall: $path" }
  }
POWERSHELL
system(env.merge("FAQIEH_TEST_ROOT"=>root, "FAQIEH_TEST_SETUP"=>setup, "FAQIEH_TEST_HELPER"=>helper),
       "pwsh", "-NoProfile", "-NonInteractive",
       "-Command", uninstall, exception: true)
