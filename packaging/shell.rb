require "fileutils"
require "werb"

module Shell
  def self.build
    root = Gem.loaded_specs.fetch("werb").full_gem_path
    platform = Werb.platform
    target = File.expand_path("../build/shells", __dir__)
    folder = File.join(target, platform)
    source = File.join(target, "src")
    FileUtils.mkdir_p([source, folder])
    FileUtils.cp_r("#{root}/shell/.", source)
    FileUtils.cp_r("#{root}/shells/#{platform}/.", folder)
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
    raise "Check the Werb data folder" unless code.sub!(/    data = data_folder\(identity\.settings.*$/, '\\0' + "\n" + '    $profile = data')
    File.write(main, code)
    shell = Gem.win_platform? ? "werb.exe" : "werb"
    Dir.chdir(source) do
      system(ENV.fetch("SPINEL", "spinel"), "shell.rb", "-O", "z", "--gc=none", "-o", File.join(folder, shell), exception: true)
    end
    ENV["WERB_SHELLS"] = target
  end
end
