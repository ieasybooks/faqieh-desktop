require "fileutils"
require "open3"
require "time"
require "zlib"
require_relative "debian"

module Apt
  def self.build(folder, files, signer:, key:)
    packages = files.map { |path| File.expand_path(path) }
    raise "Build into an empty APT repository" if File.exist?(folder) && !Dir.empty?(folder)
    FileUtils.mkdir_p(folder)
    Dir.chdir(folder) do
      # APT resolves the index against releases/latest/download/ and each
      # Filename against releases/. Cached indexes still name their own tag.
      entries = packages.map do |path|
        control, status = Open3.capture2("dpkg-scanpackages", "--multiversion", path)
        raise "Missing or unexpected package" unless status.success? && control.scan(/^Package: (.+)$/).flatten == ["faqieh"]
        version = control[/^Version: (.+)$/, 1]
        arch = control[/^Architecture: (.+)$/, 1]
        name = File.basename(path)
        raise "Unexpected package name" unless name == Faqieh::Release.files(version).fetch("linux-#{arch}")
        raise "Incorrect package digest" unless control.lines.include?("SHA256: #{Digest::SHA256.file(path).hexdigest}\n")
        raise "Missing package path" unless control.scan(/^Filename: .+$/).one?
        [version, arch, control.sub(/^Filename: .+$/, "Filename: download/v#{version}/#{name}").strip]
      end
      raise "Expected amd64 and arm64" unless entries.map { it[1] }.sort == %w[amd64 arm64]
      raise "Mixed releases" unless entries.map(&:first).uniq.one?
      data = entries.sort.map(&:last).join("\n\n") + "\n\n"
      File.write("Packages", data)
      Zlib::GzipWriter.open("Packages.gz") { it.write(data) }
      sign_indexes(signer:, key:)
    end
  end

  def self.sign_indexes(signer:, key:)
    checksums = %w[Packages Packages.gz].map do |file|
      " #{Digest::SHA256.file(file).hexdigest} #{File.size(file)} #{file}"
    end
    metadata = <<~RELEASE
      Origin: Faqieh
      Label: Faqieh
      Suite: #{Debian::SUITE}
      Codename: #{Debian::SUITE}
      Date: #{Time.now.utc.httpdate}
      Architectures: amd64 arm64
      SHA256:
      #{checksums.join("\n")}
    RELEASE
    File.write("Release", metadata)
    sign = ["gpg", "--batch", "--yes", "--local-user", signer, "--digest-algo", "SHA256"]
    system(*sign, "--clearsign", "--output", "InRelease", "Release", exception: true)
    system(*sign, "--armor", "--detach-sign", "--output", "Release.gpg", "Release", exception: true)
    system("gpgv", "--keyring", key, "InRelease", exception: true)
    system("gpgv", "--keyring", key, "Release.gpg", "Release", exception: true)
  end
end

if $PROGRAM_NAME == __FILE__
  Apt.build("apt", ARGV, signer: ENV.fetch("FAQIEH_APT_SIGNER"), key: File.expand_path(ENV.fetch("FAQIEH_APT_KEY")))
end
