require "fileutils"
require "werb"

module Shell
  def self.windows_setup(source)
    file = File.join(source, "setup_windows.rb")
    code = File.read(file)
    raise "Check the Werb setup bindings" unless code.sub!('  ffi_lib "advapi32"') { <<~'SPINEL'.rstrip }
      ffi_lib "advapi32"
        ffi_lib "shell32"
        ffi_func :SHGetFolderPathW, [:ptr, :int, :ptr, :uint32, :ptr], :int
        ffi_func :CreateMutexW, [:ptr, :int, :ptr], :ptr
        ffi_func :OpenMutexW, [:uint32, :int, :ptr], :ptr
        ffi_func :SetHandleInformation, [:ptr, :uint32, :uint32], :bool
        ffi_func :GetExitCodeProcess, [:ptr, :ptr], :bool
        ffi_func :CloseHandle, [:ptr], :bool
        ffi_func :MoveFileW, [:ptr, :ptr], :bool
        ffi_func :RemoveDirectoryW, [:ptr], :bool
        ffi_func :GetFileAttributesW, [:ptr], :uint32
        ffi_read_u32 :exit_code, 0
    SPINEL
    # The uninstall command runs after the shell exits. Only that child
    # inherits the cleanup handle, which Windows closes at process exit.
    raise "Check the Werb process launcher" unless code.sub!("def start_program(command, hidden)") { <<~'SPINEL'.rstrip }
      def start_program(command, hidden)
        launch_program(command, hidden, 0)
      end

      def launch_program(command, hidden, inherit_handles)
    SPINEL
    raise "Check the Werb handle inheritance" unless code.sub!("nil, nil, 0, hidden ?", "nil, nil, inherit_handles, hidden ?")
    raise "Check the Werb setup entry" unless code.sub!("  def self.install(silent)") { <<~'SPINEL'.rstrip }
      def self.remove_setup_folder(folder)
        process = start_program("cmd.exe /c rmdir /s /q \"#{folder}\"", true)
        return if process == nil
        WinSetup.WaitForSingleObject(process, 0xffff_ffff)
        WinSetup.CloseHandle(process)
      end

      def self.check_installation(source, folder, check)
        helper = "#{source}\\app\\runtime\\FaqiehUpdate.exe"
        process = start_program("\"#{helper}\" #{check} \"#{folder}\"", true)
        return 8 if process == nil
        status = Win.malloc(4)
        waited = WinSetup.WaitForSingleObject(process, 0xffff_ffff)
        result = 8
        if waited == 0 && WinSetup.GetExitCodeProcess(process, status)
          result = WinSetup.exit_code(status)
        end
        WinSetup.CloseHandle(process)
        Win.free(status)
        result
      end

      def self.refuse_removal(name, folder, result, silent, uninstall)
        if result == 7
          Desktop.alert(name, "Move any libraries or personal files out of this folder, then try again.\n\n#{folder}") unless silent
          exit 7
        end
        if result == 9
          Desktop.alert(name, "The folder is a link or its installation file list is missing. Close Faqieh and run Setup. If Setup cannot offer a backup, move the remaining files to a safe folder first.\n\n#{folder}") unless silent
          exit 9
        end
        if uninstall
          Desktop.alert(name, "Could not check the installation folder. Run Faqieh Setup again to repair the installation before uninstalling.\n\n#{folder}") unless silent
        else
          Desktop.alert(name, "Could not check the installation folder. Check folder permissions and try again with a fresh copy of Faqieh Setup.\n\n#{folder}") unless silent
        end
        exit 8
      end

      def self.lock_operation(name, silent)
        mutex = WinSetup.CreateMutexW(nil, 0, wide(name))
        exit 1 if mutex == nil
        result = WinSetup.WaitForSingleObject(mutex, 0)
        cleanup = WinSetup.OpenMutexW(0x0010_0000, 0, wide("Local\\FaqiehCleanup"))
        if (result != 0 && result != 128) || cleanup != nil
          WinSetup.CloseHandle(cleanup) if cleanup != nil
          WinSetup.CloseHandle(mutex)
          Desktop.alert("Faqieh", "Setup, uninstall or an update is already running.") unless silent
          exit 1
        end
      end

      def self.install(silent)
        # The updater holds this mutex for its own silent Setup child.
        Setup.lock_operation("Local\\FaqiehUpdate", silent) unless silent && ENV["FAQIEH_UPDATE_SETUP"] == "1"
        Setup.lock_operation("Local\\FaqiehSetup", silent)
    SPINEL
    # Use the same known Desktop folder as the rollback helper, including
    # installations where OneDrive redirects it outside the user profile.
    raise "Check the Werb Desktop path" unless code.sub!(/def shortcuts_for\(name\).*?^end$/m) { <<~'SPINEL'.rstrip }
      def shortcuts_for(name)
        desktop = "#{ENV["USERPROFILE"] || "."}\\Desktop"
        path = Win.malloc(520)
        desktop = ruby_string(path) if WinSetup.SHGetFolderPathW(nil, 0x10, nil, 0, path) == 0
        Win.free(path)
        ["#{ENV["APPDATA"] || "."}\\Microsoft\\Windows\\Start Menu\\Programs\\#{name}.lnk",
         "#{desktop}\\#{name}.lnk"]
      end
    SPINEL
    # Each installed window holds a handle until process exit. Check after confirmation
    # and before Werb removes shortcuts, registration or any installed files.
    main = File.join(source, "shell.rb")
    entry = File.read(main)
    raise "Check the Werb Windows launch" unless entry.sub!(/^    Setup\.install\(target == "--silent"\)\n    exit 0\n  end$/) { |setup| setup + <<~'SPINEL'.rstrip }

      WinSetup.CreateMutexW(nil, 0, wide("Local\\FaqiehWindow")) if target.nil? && File.exist?(bundled)
    SPINEL
    File.write(main, entry)
    raise "Check the Werb missing inventory warning" unless code.sub!(/^    unless File\.exist\?\(list\).*?^    end$/m) { <<~'SPINEL'.rstrip }
        Setup.refuse_removal(name, home, 9, silent, true) unless File.exist?(list)
    SPINEL
    raise "Check the Werb uninstall entry" unless code.sub!(/^    shortcuts_for\(name\).*WinSetup\.DeleteFileW.*$/) { |remove| <<~'SPINEL' + remove }
        Setup.lock_operation("Local\\FaqiehUpdate", silent)
        Setup.lock_operation("Local\\FaqiehSetup", silent)
        window = WinSetup.OpenMutexW(0x0010_0000, 0, wide("Local\\FaqiehWindow"))
        if window != nil
          WinSetup.CloseHandle(window)
          Desktop.alert(name, "Close Faqieh and run Uninstall again.") unless silent
          exit 1
        end
        check = Setup.check_installation(home, home, "--check-uninstall")
        Setup.refuse_removal(name, home, check, silent, true) unless check == 0
        cleanup = WinSetup.CreateMutexW(nil, 0, wide("Local\\FaqiehCleanup"))
        exit 1 if cleanup == nil
        exit 1 unless WinSetup.SetHandleInformation(cleanup, 1, 1)
    SPINEL
    raise "Check the Werb uninstall launcher" unless code.sub!(/^    start_program\(command, true\)$/) { <<~'SPINEL'.rstrip }
        process = launch_program(command, true, 1)
        exit 1 if process == nil
        WinSetup.CloseHandle(process)
    SPINEL
    # del and rmdir may fail while an executable is locked. Leave the
    # installation marker for a later reinstall if any tracked item remains.
    # Werb runs a dedicated cmd.exe /c, so exit that process on a lock.
    raise "Check the Werb uninstall cleanup" unless code.sub!(/^    command \+= .*#\{list\}.*$/) { |last| <<~'SPINEL' + last }
        File.read(list).each_line do |file|
          item = file.chomp
          item = item[0, item.size - 1] if item.end_with?("/")
          command += " & (if exist \"#{home}\\#{item}\" exit 1)"
        end
    SPINEL
    # A manually launched installer can run over an existing installation.
    # Extract beside it so a failed write cannot leave a mixture of versions.
    raise "Check the Werb setup destination" unless code.sub!("    WinSetup.CreateDirectoryW(wide(home), nil)") { <<~'SPINEL'.rstrip }
        destination = home
        home = "#{destination}.setup-#{Process.pid}"
        if !WinSetup.CreateDirectoryW(wide(home), nil)
          Desktop.alert(name, "Could not create the installation folder.") unless silent
          exit 1
        end
    SPINEL
    raise "Check the Werb shortcut setup" unless code.sub!('    icon = app if icon.empty?') { <<~'SPINEL'.rstrip }
        unless File.exist?("#{home}\\runtime\\bin\\ruby.exe") && File.exist?("#{home}\\app\\server.rb") && File.exist?(app)
          Setup.remove_setup_folder(home)
          Desktop.alert(name, "Installation was incomplete.") unless silent
          exit 1
        end
        previous = "#{destination}.old-#{Process.pid}"
        attributes = WinSetup.GetFileAttributesW(wide(destination))
        replacing = attributes != -1 && attributes != 0xffff_ffff
        keep_backup = false
        if replacing
          check = Setup.check_installation(home, destination, "--check-installation")
          if check == 9 && !silent
            # Move only the folder or link itself. Never remove a backup
            # for which we cannot establish ownership of the contents.
            previous = "#{destination}.backup-#{Process.pid}"
            unless ask(name, "This folder is a link or its installation file list is missing.\n\n#{destination}\n\nKeep the folder or link as a backup and install a new copy of Faqieh?\n\n#{previous}")
              Setup.remove_setup_folder(home)
              exit 9
            end
            keep_backup = true
          elsif check != 0
            Setup.remove_setup_folder(home)
            Setup.refuse_removal(name, destination, check, silent, false)
          end
        end
        if replacing && !keep_backup && !File.exist?("#{destination}\\installed.txt")
          # An uninstall can leave an empty folder. Never move it aside for
          # recursive cleanup: a personal file may have arrived since inspection.
          unless WinSetup.RemoveDirectoryW(wide(destination))
            check = Setup.check_installation(home, destination, "--check-installation")
            Setup.remove_setup_folder(home)
            Setup.refuse_removal(name, destination, check, silent, false) unless check == 0
            Desktop.alert(name, "Close programs using this empty folder, check its permissions and try again.\n\n#{destination}") unless silent
            exit 8
          end
          replacing = false
        end
        if replacing
          # Windows can rename a junction even while its target is open.
          window = WinSetup.OpenMutexW(0x0010_0000, 0, wide("Local\\FaqiehWindow"))
          if window != nil || !WinSetup.MoveFileW(wide(destination), wide(previous))
            WinSetup.CloseHandle(window) if window != nil
            Setup.remove_setup_folder(home)
            Desktop.alert(name, "Close Faqieh and run Setup again.") unless silent
            exit 1
          end
        end
        unless WinSetup.MoveFileW(wide(home), wide(destination))
          restored = !replacing || WinSetup.MoveFileW(wide(previous), wide(destination))
          Setup.remove_setup_folder(home)
          message = "Setup could not replace the installation."
          message += "\n\nThe previous installation is still here.\n\n#{previous}" unless restored
          Desktop.alert(name, message) unless silent
          exit 1
        end
        if replacing && !keep_backup
          # Recheck after the rename. Files may have arrived between the
          # first check and the switch to the new installation.
          check = Setup.check_installation(destination, previous, "--check-installation")
          if check == 0 && File.exist?("#{previous}\\installed.txt")
            Setup.remove_setup_folder(previous)
          else
            Desktop.alert(name, "Faqieh was installed. The previous folder changed, so Setup kept it here.\n\n#{previous}") unless silent
          end
        end
        home = destination
        app = "#{home}\\#{files[0].split("|")[0]}"
        icon = app
        files.each do |entry|
          filename = entry.split("|")[0]
          icon = "#{home}\\#{filename}" if filename.end_with?(".ico")
        end
    SPINEL
    code.gsub!(/^ +Desktop\.alert\("#\{name\} Setup", "#\{parts\[0\]\} could not be (?:written|unpacked).*$/) do |message|
      '        Setup.remove_setup_folder(home)' + "\n" + message
    end
    write = "WinSetup.fwrite(buffer, 1, got, out)"
    raise "Check the Werb setup writer" unless code.sub!(write, "break if #{write} != got")
    raise "Check the Werb setup close" unless code.sub!("Win.fclose(out)\n  Win.free(buffer)\n  left == 0",
      "closed = Win.fclose(out)\n  Win.free(buffer)\n  closed == 0 && left == 0")
    # Keep tar's exit status. A failed extraction can still leave a directory.
    raise "Check the Werb setup unpacker" unless code.sub!(/ & del \/q .*?^end$/m) { <<~'SPINEL'.rstrip }
      "
        process = start_program(command, true)
        return false if process == nil
        status = Win.malloc(4)
        waited = WinSetup.WaitForSingleObject(process, 0xffff_ffff)
        success = waited == 0 && WinSetup.GetExitCodeProcess(process, status) && WinSetup.exit_code(status) == 0
        WinSetup.CloseHandle(process)
        Win.free(status)
        WinSetup.DeleteFileW(wide("#{home}\\#{zip}"))
        success && File.exist?("#{home}\\#{folder}")
      end
    SPINEL
    File.write(file, code)
  end

  # Werb closes its Windows server job with the window. Launch the installer
  # from the shell so it can wait for Ruby and the web view to exit.
  def self.windows_updates(source)
    file = File.join(source, "desktop_windows.rb")
    shell = File.read(file)
    timer = <<~'SPINEL'
      if a == 1
        Win.KillTimer(window, 1) if check_server
      elsif a == 3
        pid = Process.pid.to_s
        request = "#{$profile}/tmp/update-#{pid}-#{$server_port}"
        if File.exist?(request)
          values = File.read(request).split("|")
          if WinSetup.DeleteFileW(wide(request))
            folder = "#{$profile}/updates"
            version = values[0]
            package = "#{folder}/Faqieh-#{version}-windows-x86_64-setup.exe"
            helper = "#{request}.#{values[4].to_i}.exe"
            Process.spawn(helper, File.dirname(File.expand_path($0)), package, version, values[1], pid, values[2], values[3], chdir: folder, out: File::NULL, err: File::NULL)
          end
        end
    SPINEL
    original = "    if a == 1\n      Win.KillTimer(window, 1) if check_server"
    raise "Check the Werb window timer" unless shell.sub!(original, timer.rstrip.gsub(/^/, "    "))
    raise "Check the Werb Windows run loop" unless shell.sub!("    message = Win.malloc(64)", "    Win.SetTimer($window, 3, 500, nil)\n    message = Win.malloc(64)")
    File.write(file, shell)
  end

  # Opening a search match is a navigation. The new document does not inherit
  # the click that requested playback at the transcript timestamp.
  def self.configure_webview(source, platform)
    if platform.start_with?("linux")
      file = File.join(source, "desktop_linux.rb")
      code = File.read(file)
      raise "Check the Werb GTK bindings" unless code.sub!("  ffi_func :webkit_web_view_new, [], :ptr", <<~'SPINEL'.rstrip)
        ffi_func :gtk_window_maximize, [:ptr], :void
        ffi_func :webkit_web_view_get_type, [], :size_t
        ffi_func :webkit_web_view_get_settings, [:ptr], :ptr
        ffi_func :webkit_settings_get_hardware_acceleration_policy, [:ptr], :int
        ffi_func :gtk_settings_get_default, [], :ptr
        ffi_func :g_object_set, [:ptr, :str, :int, :ptr], :void
        ffi_func :webkit_website_policies_new_with_policies, [:str, :int, :ptr], :ptr
        ffi_func :g_object_new, [:size_t, :str, :ptr, :ptr], :ptr
        ffi_func :g_object_unref, [:ptr], :void
      SPINEL
      raise "Check the Werb GTK web view" unless code.sub!("    $webview = Gtk.webkit_web_view_new", <<~'SPINEL'.rstrip)
        policies = Gtk.webkit_website_policies_new_with_policies("autoplay", 0, nil)
        $webview = Gtk.g_object_new(Gtk.webkit_web_view_get_type, "website-policies", policies, nil)
        Gtk.g_object_unref(policies)
        # WebKitGTK 2.52 can enter accelerated compositing during a view
        # transition even when it reported WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER.
        settings = Gtk.webkit_web_view_get_settings($webview)
        if Gtk.webkit_settings_get_hardware_acceleration_policy(settings) == 2
          Gtk.g_object_set(Gtk.gtk_settings_get_default, "gtk-enable-animations", 0, nil)
        end
      SPINEL
      raise "Check the Werb GTK window show" unless code.sub!(
        "    Gtk.gtk_widget_show_all($window)",
        "    Gtk.gtk_window_maximize($window)\n    Gtk.gtk_widget_show_all($window)"
      )
    elsif platform.start_with?("macos")
      file = File.join(source, "desktop_macos.rb")
      code = File.read(file)
      raise "Werb now sets a navigation response policy" if code.include?("decidePolicyForNavigationResponse")
      delegate = '    shell_class = ObjC.objc_allocateClassPair(objc_class("NSObject"), "RubyShell", 0)'
      raise "Check the Werb Mac navigation delegate" unless code.sub!(delegate, <<~'SPINEL'.rstrip)
        base = objc_class("FaqiehNavigationDelegate")
        if base == nil
          STDERR.puts "Missing Mac navigation delegate"
          exit 1
        end
        shell_class = ObjC.objc_allocateClassPair(base, "RubyShell", 0)
      SPINEL
      original = '    $webview = make_webview(frame, ObjC.msg(objc_class("WKWebViewConfiguration"), selector("new")))'
      raise "Check the Werb Mac web view" unless code.sub!(original, <<~'SPINEL'.rstrip)
        configuration = ObjC.msg(objc_class("WKWebViewConfiguration"), selector("new"))
        ObjC.msg_l(configuration, selector("setMediaTypesRequiringUserActionForPlayback:"), 2)
        $webview = make_webview(frame, configuration)
      SPINEL
      raise "Check the Werb Mac window content" unless code.sub!(
        '    ObjC.msg_p($window, selector("setContentView:"), $webview)',
        "    ObjC.msg_p($window, selector(\"setContentView:\"), $webview)\n    ObjC.msg_p($shell, selector(\"maximizeWindow:\"), $window)"
      )
    else
      file = File.join(source, "desktop_windows.rb")
      code = File.read(file)
      # A shortcut's STARTUPINFO overrides the first ShowWindow call.
      raise "Check the Werb Windows show" unless code.sub!(
        "    Win.ShowWindow($window, 5)",
        "    Win.ShowWindow($window, 3)\n    Win.ShowWindow($window, 3)"
      )
      raise "Check the Werb WebView2 startup" unless code.sub!('    loader = Win.LoadLibraryW(wide("WebView2Loader.dll"))', <<~'SPINEL'.rstrip)
        flags = ENV["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] || ""
        ENV["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] = "#{flags} --autoplay-policy=no-user-gesture-required".strip
        loader = Win.LoadLibraryW(wide("WebView2Loader.dll"))
      SPINEL
    end
    File.write(file, code)
  end

  def self.build
    root = Gem.loaded_specs.fetch("werb").full_gem_path
    platform = Werb.platform
    target = File.expand_path("../build/shells", __dir__)
    folder = File.join(target, platform)
    source = File.join(target, "src")
    FileUtils.mkdir_p([source, folder])
    FileUtils.cp_r("#{root}/shell/.", source)
    FileUtils.cp_r("#{root}/shells/#{platform}/.", folder)
    configure_webview(source, platform)
    if Gem.win_platform?
      windows_setup(source)
      windows_updates(source)
    end
    link = []
    if platform.start_with?("macos")
      navigation = File.join(source, "macos-navigation.o")
      system("xcrun", "clang", "-fobjc-arc", "-fmodules", "-fblocks", "-Os", "-c", File.join(__dir__, "macos-navigation.m"),
             "-o", navigation, exception: true)
      link = ["--link", navigation]
      FileUtils.mkdir_p("runtime")
      system("xcrun", "clang", "-Os", "-fblocks", "-framework", "Network", File.join(__dir__, "macos-network.c"),
             "-o", "runtime/FaqiehNetwork", exception: true)
    end
    desktop = File.join(source, "desktop_core.rb")
    code = File.read(desktop)
    original = "Desktop.load_url($app_url)"
    raise "Check the Werb launch API" unless code.include?(original)
    # Only the native shell gets the one-use launch form. Never pass a token in a URL.
    code.sub!(original, <<~'SPINEL')
      port = $app_url.split(":")[2].to_s.split("/")[0]
      launch = "#{$profile}/tmp/launch-#{port}.html"
      if File.exist?(launch)
        Desktop.load_html(File.read(launch))
      else
        Desktop.load_html("<p>Faqieh could not start.</p>")
      end
    SPINEL
    File.write(desktop, code)
    main = File.join(source, "shell.rb")
    code = File.read(main)
    code.sub!("target = ARGV[0]", '$profile = ENV["FAQIEH_DATA"] || ""' + "\n" + "target = ARGV[0]")
    raise "Check the Werb data folder" unless code.sub!(/    data = data_folder\(identity\.settings.*$/, '\\0' + "\n" + '    $profile = data' + "\n" + '    ENV["FAQIEH_WINDOW_PID"] = Process.pid.to_s')
    File.write(main, code)
    shell = Gem.win_platform? ? "werb.exe" : "werb"
    Dir.chdir(source) do
      compiler = ENV.fetch("SPINEL", "spinel")
      system(compiler, "shell.rb", "-O", "z", "--gc=none", *link, "-o", File.join(folder, shell), exception: true)
      if platform.start_with?("macos")
        # The precompiled keeper may have been linked for a newer macOS.
        system(compiler, "serve.rb", "-O", "z", "--gc=none", "-o", File.join(folder, "werb-serve"), exception: true)
      end
    end
    ENV["WERB_SHELLS"] = target
  end
end
