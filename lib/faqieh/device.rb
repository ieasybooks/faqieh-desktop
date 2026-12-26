require "open3"
require "openssl"

module Faqieh
  module Device
    SpaceUnavailable = Class.new(StandardError)
    # Only the bundled Ruby runtime should load Werb's private Linux libraries.
    HOST_ENV = if RUBY_PLATFORM.include?("linux")
      names = ENV.keys.grep(/\A(?:BUNDLE_|BUNDLER_|GEM_|RUBY|WERB_)/)
      (names + %w[LD_LIBRARY_PATH SECRET_KEY_BASE]).to_h { |key| [key, nil] }
    else
      {}
    end.freeze

    # Bundled OpenSSL's compiled defaults can refer to the build machine.
    def self.https
      options = {use_ssl: true, verify_mode: OpenSSL::SSL::VERIFY_PEER}
      return options unless ENV["WERB_ROOT"] || ENV["WERB_DATA"]
      options[:ca_file] = if Gem.win_platform?
        File.expand_path("../../runtime/cert.pem", __dir__)
      elsif RUBY_PLATFORM.include?("darwin")
        "/etc/ssl/cert.pem"
      else
        "/etc/ssl/certs/ca-certificates.crt"
      end
      options
    end

    if Gem.win_platform?
      require "ffi"

      module Windows
        extend FFI::Library
        ffi_lib "kernel32.dll"
        attach_function :GetDiskFreeSpaceExW, [:buffer_in, :pointer, :pointer, :pointer], :int

        def self.free_bytes(directory)
          # UNC shares require a trailing backslash.
          path = (File.join(directory, "").tr("/", "\\") + "\0").encode("UTF-16LE")
          available = FFI::MemoryPointer.new(:uint64)
          raise SpaceUnavailable if GetDiskFreeSpaceExW(path, available, nil, nil).zero?
          available.read_uint64
        end
      end
    end

    module_function

    def free_bytes(directory)
      return Windows.free_bytes(directory) if Gem.win_platform?

      output, status = Open3.capture2(HOST_ENV.merge("LC_ALL" => "C"), "df", "-Pk", directory, err: File::NULL)
      blocks = Integer(output.lines.last.to_s.split[3], exception: false) if status.success?
      raise SpaceUnavailable unless blocks
      blocks * 1024
    rescue SystemCallError, IOError
      raise SpaceUnavailable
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
        output, status = Open3.capture2(HOST_ENV, "gdbus", "call", "--system", "--dest", "org.freedesktop.NetworkManager",
          "--object-path", "/org/freedesktop/NetworkManager", "--method", "org.freedesktop.DBus.Properties.Get",
          "org.freedesktop.NetworkManager", "Metered", err: File::NULL)
        output.match?(/uint32 [13]>/) if status.success? && output.match?(/uint32 [1-4]>/)
      end
    rescue Errno::ENOENT
      nil
    end
  end
end
