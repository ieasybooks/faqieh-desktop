require_relative "debian"
require_relative "apt"
require "minitest/autorun"

class AptTest < Minitest::Test
  def test_upgrade_from_a_signed_repository
    Dir.mktmpdir do |tmp|
      previous = ENV["GNUPGHOME"]
      ENV["GNUPGHOME"] = File.join(tmp, "gpg")
      Dir.mkdir(ENV["GNUPGHOME"], 0o700)
      system("gpg", "--batch", "--passphrase", "", "--quick-generate-key", "Faqieh Test <test@example.test>", "ed25519", "sign", "1d", exception: true)
      key = File.join(tmp, "key.gpg")
      system("gpg", "--output", key, "--export", exception: true)
      signer = "test@example.test"
      folder = File.join(tmp, "apt")
      packages = %w[amd64 arm64].map do |arch|
        root = File.join(tmp, arch)
        FileUtils.mkdir_p(File.join(root, "DEBIAN"))
        File.write(File.join(root, "DEBIAN/control"), <<~CONTROL)
          Package: faqieh
          Version: 0.0.2
          Architecture: #{arch}
          Maintainer: Faqieh Test <test@example.test>
          Description: test
          Depends: libgtk-3-0
        CONTROL
        path = File.join(tmp, "faqieh_0.0.2_#{arch}.deb")
        system("dpkg-deb", "--root-owner-group", "--build", root, path, exception: true)
        Debian.build(path, key:)
        system("dpkg-deb", "-x", path, root, exception: true)
        source = File.read(File.join(root, "etc/apt/sources.list.d/faqieh.sources"))
        assert_includes source, "Signed-By: #{Debian::KEY}"
        assert_equal 1, source.scan("URIs:").size
        assert_equal File.binread(key), File.binread(File.join(root, Debian::KEY))
        path
      end
      Apt.build(folder, packages, signer:, key:)
      assert_raises(RuntimeError) { Apt.build(folder, packages, signer:, key:) }
      Dir.chdir(folder) do
        indexes = Dir["dists/stable/main/*/Packages"]
        indexes.each do |index|
          data = File.read(index)
          data << "\n" + data.sub("Package: faqieh", "Package: unrequested")
          File.write(index, data)
          Zlib::GzipWriter.open("#{index}.gz") { |zip| zip.write(data) }
        end
        Apt.sign_indexes("dists/stable", indexes.flat_map { [it, "#{it}.gz"] }, signer:, key:)
      end
      check_apt(tmp, folder, key)
      File.open(File.join(folder, "dists/stable/InRelease"), "r+") do |file|
        file.write(file.read.sub("Origin: Faqieh", "Origin: Changed").tap { file.rewind })
      end
      refute system("gpgv", "--keyring", key, File.join(folder, "dists/stable/InRelease"), err: File::NULL)
    ensure
      ENV["GNUPGHOME"] = previous
    end
  end

  private

  def check_apt(tmp, folder, key)
    FileUtils.mkdir_p(["lists/partial","cache/archives/partial","empty"].map { File.join(tmp, it) })
    source = File.read("#{tmp}/amd64/etc/apt/sources.list.d/faqieh.sources")
    File.write("#{tmp}/faqieh.sources", source.sub(Debian::URL, "file:#{folder}").sub(Debian::KEY, key))
    File.write("#{tmp}/status", "Package: faqieh\nStatus: install ok installed\nVersion: 0.0.1\nArchitecture: amd64\nDescription: test\n\n")
    File.write("#{tmp}/apt.conf", <<~CONFIG)
      Dir::Etc::sourcelist "#{tmp}/faqieh.sources";
      Dir::Etc::sourceparts "#{tmp}/empty";
      Dir::Etc::preferences "#{tmp}/amd64/etc/apt/preferences.d/faqieh";
      Dir::Etc::preferencesparts "#{tmp}/empty";
      Dir::Etc::parts "#{tmp}/empty";
      Dir::Cache "#{tmp}/cache";
      Dir::State "#{tmp}";
      Dir::State::status "#{tmp}/status";
      APT::Architecture "amd64";
      APT::Architectures { "amd64"; "arm64"; };
      Acquire::Languages "none";
    CONFIG
    env = {"APT_CONFIG" => "#{tmp}/apt.conf"}
    system(env, "apt-get", "update", "-qq", exception: true)
    text, status = Open3.capture2(env, "apt-cache", "policy", "faqieh")
    assert status.success?
    assert_includes text, "Candidate: 0.0.2"
    policy, = Open3.capture2(env, "apt-cache", "policy", "unrequested", "faqieh:arm64")
    assert_includes policy, "Candidate: (none)"
    assert_includes policy, "Candidate: 0.0.2"
  end
end
