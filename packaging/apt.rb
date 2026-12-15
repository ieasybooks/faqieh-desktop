require "digest"
require "fileutils"
require "open3"
require "time"
require "zlib"

module Apt
  def self.build(folder, files, signer:, key:)
    packages = files.map { |path| File.expand_path(path) }
    raise "Build into an empty APT repository" if File.exist?(folder) && !Dir.empty?(folder)
    FileUtils.mkdir_p(folder)
    Dir.chdir(folder) do
      FileUtils.mkdir_p("pool")
      release = "dists/stable"
      versions = []
      outputs = []
      architectures = packages.map do |path|
        package, version, arch = %w[Package Version Architecture].map do |field|
          value, status = Open3.capture2("dpkg-deb", "-f", path, field)
          raise "Invalid Debian archive" unless status.success?
          value.strip
        end
        raise "Unexpected package" unless package == "faqieh" && File.basename(path) == "faqieh_#{version}_#{arch}.deb"
        raise "Unexpected architecture or version" unless %w[amd64 arm64].include?(arch) && version.match?(/\A0\.0\.[1-9]\d*\z/)
        versions << version
        FileUtils.cp(path, "pool")
        directory = "#{release}/main/binary-#{arch}"
        FileUtils.mkdir_p(directory)
        data, status = Open3.capture2("dpkg-scanpackages", "--arch", arch, "pool")
        raise "Incomplete package list" unless status.success? && data.scan(/^Package: (.+)$/).flatten == ["faqieh"] &&
          data.lines.include?("SHA256: #{Digest::SHA256.file(path).hexdigest}\n")
        index = "#{directory}/Packages"
        File.write(index, data)
        Zlib::GzipWriter.open("#{index}.gz") { |zip| zip.write(data) }
        outputs.push(index, "#{index}.gz")
        arch
      end
      raise "Unexpected architecture" unless architectures.sort == %w[amd64 arm64]
      raise "Mixed releases" unless versions.uniq.size == 1
      sign_indexes(release, outputs, signer:, key:)
    end
  end

  def self.sign_indexes(release, outputs, signer:, key:)
    checksums = outputs.sort.map do |file|
      " #{Digest::SHA256.file(file).hexdigest} #{File.size(file)} #{file.delete_prefix(release + "/")}"
    end
    metadata = <<~RELEASE
      Origin: Faqieh
      Label: Faqieh
      Suite: stable
      Codename: stable
      Date: #{Time.now.utc.httpdate}
      Architectures: amd64 arm64
      Components: main
      Acquire-By-Hash: yes
      SHA256:
      #{checksums.join("\n")}
    RELEASE
    outputs.each do |file|
      hashes = File.join(File.dirname(file), "by-hash", "SHA256")
      FileUtils.mkdir_p(hashes)
      FileUtils.cp(file, File.join(hashes, Digest::SHA256.file(file).hexdigest))
    end
    File.write("#{release}/Release", metadata)
    sign = ["gpg", "--batch", "--yes", "--local-user", signer, "--digest-algo", "SHA256"]
    system(*sign, "--clearsign", "--output", "#{release}/InRelease", "#{release}/Release", exception: true)
    system(*sign, "--armor", "--detach-sign", "--output", "#{release}/Release.gpg", "#{release}/Release", exception: true)
    system("gpgv", "--keyring", key, "#{release}/InRelease", exception: true)
  end
end

if $PROGRAM_NAME == __FILE__
  Apt.build("pages/apt", ARGV, signer: ENV.fetch("FAQIEH_APT_SIGNER"), key: File.expand_path(ENV.fetch("FAQIEH_APT_KEY")))
end
