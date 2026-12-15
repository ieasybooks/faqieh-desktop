require "fileutils"
require "werb"

module Shell
  # Werb closes its Windows server job with the window. Launch the installer
  # from the shell so it can wait for Ruby and the web view to exit.
  def self.windows_updates(source)
    file = File.join(source, "desktop_windows.rb")
    shell = File.read(file)
    raise "Check the Werb window timer" unless shell.sub!("    if a == 1\n      Win.KillTimer(window, 1) if check_server", <<~'SPINEL'.rstrip)
      if a == 1
        Win.KillTimer(window, 1) if check_server
      elsif a == 3
        pid = Process.pid.to_s
        request = "#{$profile}/tmp/update-#{pid}-#{$server_port}"
        if File.exist?(request)
          Win.KillTimer(window, 3)
          values = File.read(request).split("|")
          folder = "#{$profile}/updates"
          version = values[0]
          package = "#{folder}/Faqieh-#{version}-windows-x86_64-setup.exe"
          Process.spawn("#{folder}/FaqiehUpdate.exe", File.dirname(File.expand_path($0)), package, version, values[1], pid, values[2], chdir: folder, out: File::NULL, err: File::NULL)
        end
    SPINEL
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
    elsif platform.start_with?("macos")
      file = File.join(source, "desktop_macos.rb")
      code = File.read(file)
      original = '    $webview = make_webview(frame, ObjC.msg(objc_class("WKWebViewConfiguration"), selector("new")))'
      raise "Check the Werb Mac web view" unless code.sub!(original, <<~'SPINEL'.rstrip)
        configuration = ObjC.msg(objc_class("WKWebViewConfiguration"), selector("new"))
        ObjC.msg_l(configuration, selector("setMediaTypesRequiringUserActionForPlayback:"), 2)
        $webview = make_webview(frame, configuration)
      SPINEL
    else
      file = File.join(source, "desktop_windows.rb")
      code = File.read(file)
      raise "Check the Werb WebView2 startup" unless code.sub!('    loader = Win.LoadLibraryW(wide("WebView2Loader.dll"))', <<~'SPINEL'.rstrip)
        flags = ENV["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] || ""
        ENV["WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"] = "#{flags} --autoplay-policy=no-user-gesture-required"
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
    windows_updates(source) if Gem.win_platform?
    if platform.start_with?("macos")
      FileUtils.mkdir_p("runtime")
      system("xcrun", "clang", "-Os", "-fblocks", "-framework", "Network", "packaging/macos-network.c",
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
      system(ENV.fetch("SPINEL", "spinel"), "shell.rb", "-O", "z", "--gc=none", "-o", File.join(folder, shell), exception: true)
    end
    ENV["WERB_SHELLS"] = target
  end
end
