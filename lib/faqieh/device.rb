require "open3"

module Faqieh
  module Device
    module_function

    def free_bytes(directory)
      if Gem.win_platform?
        output, status = Open3.capture2({"FAQIEH_DIR" => directory}, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
          "(Get-Item -LiteralPath $env:FAQIEH_DIR).PSDrive.Free")
        return Integer(output) if status.success?
      else
        output, status = Open3.capture2({"LC_ALL" => "C"}, "df", "-Pk", directory)
        return Integer(output.lines.last.split[3]) * 1024 if status.success?
      end
      raise IOError, "Could not determine free space"
    end

    def metered?
      if Gem.win_platform?
        command = '[Windows.Networking.Connectivity.NetworkInformation,Windows.Networking.Connectivity,ContentType=WindowsRuntime]::GetInternetConnectionProfile().GetConnectionCost().NetworkCostType'
        output, status = Open3.capture2("powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command)
        %w[Fixed Variable].include?(output.strip) if status.success? && !output.strip.empty? && output.strip != 'Unknown'
      elsif RUBY_PLATFORM.include?("darwin")
        output, status = Open3.capture2(File.expand_path("../../runtime/FaqiehNetwork", __dir__))
        output.strip == "metered" if status.success?
      else
        output, status = Open3.capture2("gdbus", "call", "--system", "--dest", "org.freedesktop.NetworkManager",
          "--object-path", "/org/freedesktop/NetworkManager", "--method", "org.freedesktop.DBus.Properties.Get",
          "org.freedesktop.NetworkManager", "Metered", err: File::NULL)
        output.match?(/uint32 [13]>/) if status.success? && output.match?(/uint32 [1-4]>/)
      end
    rescue Errno::ENOENT
      nil
    end
  end
end
