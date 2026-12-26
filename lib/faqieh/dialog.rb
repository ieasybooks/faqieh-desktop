require "open3"
require_relative "device"

module Faqieh
  module Dialog
    module_function

    def folder
      choose
    end

    def save(suggestion)
      name = File.basename(suggestion).gsub(/[[:cntrl:]]|[<>:"\\|?*]/, "_")
      choose(name)
    end

    def choose(name = nil)
      if Gem.win_platform?
        script = <<~'POWERSHELL'
          Add-Type -AssemblyName System.Windows.Forms
          [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
          if ($env:FAQIEH_SUGGESTION) {
            $dialog = New-Object System.Windows.Forms.SaveFileDialog
            $dialog.FileName = $env:FAQIEH_SUGGESTION
            if ($dialog.ShowDialog() -eq 'OK') { $dialog.FileName }
          } else {
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            if ($dialog.ShowDialog() -eq 'OK') { $dialog.SelectedPath }
          }
        POWERSHELL
        result, status = Open3.capture2({"FAQIEH_SUGGESTION"=>name}, "powershell.exe", "-STA", "-NoProfile", "-Command", script)
      elsif RUBY_PLATFORM.include?("darwin")
        expression = name ? 'choose file name default name (system attribute "FAQIEH_SUGGESTION")' : "choose folder"
        result, status = Open3.capture2({"FAQIEH_SUGGESTION"=>name}, "/usr/bin/osascript", "-e", "POSIX path of (#{expression})")
      else
        args = name ? ["--save", "--confirm-overwrite", "--filename=#{name}"] : ["--directory"]
        result, status = Open3.capture2(Device::HOST_ENV, "zenity", "--file-selection", *args)
      end
      result = result.force_encoding("UTF-8").chomp
      result if status.success? && !result.empty?
    end
  end
end
