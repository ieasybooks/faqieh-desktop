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
      releases = File.join(tmp, "releases")
      folder = File.join(releases, "latest/download")
      tagged = File.join(releases, "download/v0.0.2")
      FileUtils.mkdir_p(tagged)
      packages = %w[amd64 arm64].map do |arch|
        root = File.join(tmp, arch)
        FileUtils.mkdir_p(File.join(root, "DEBIAN"))
        File.chmod(0o755, File.join(root, "DEBIAN"))
        File.write(File.join(root, "DEBIAN/control"), <<~CONTROL)
          Package: faqieh
          Version: 0.0.2
          Architecture: #{arch}
          Maintainer: Faqieh Test <test@example.test>
          Description: test
          Depends: libgtk-3-0
        CONTROL
        path = File.join(tagged, "faqieh_0.0.2_#{arch}.deb")
        system("dpkg-deb", "--root-owner-group", "--build", root, path, exception: true)
        Debian.build(path, key:)
        depends = IO.popen(["dpkg-deb", "-f", path, "Depends"], &:read).strip.split(", ")
        assert_includes depends, "libc6 (>= 2.38)"
        assert_includes depends, "libgtk-3-0"
        system("dpkg-deb", "-x", path, root, exception: true)
        source = File.read(File.join(root, "etc/apt/sources.list.d/faqieh.sources"))
        assert_includes source, "Signed-By: #{Debian::KEY}"
        assert_includes source, "URIs: https://github.com/ieasybooks/faqieh-desktop/releases/"
        assert_includes source, "Suites: latest/download/"
        refute_includes source, "Components:"
        assert_equal File.binread(key), File.binread(File.join(root, Debian::KEY))
        path
      end
      assert_raises(RuntimeError) { Apt.build(File.join(tmp, "partial"), packages.take(1), signer:, key:) }
      Apt.build(folder, packages, signer:, key:)
      assert_raises(RuntimeError) { Apt.build(folder, packages, signer:, key:) }
      Dir.chdir(folder) do
        data = File.read("Packages")
        assert_equal packages.map { "download/v0.0.2/#{File.basename(it)}" }, data.scan(/^Filename: (.+)$/).flatten
        assert_equal data, Zlib::GzipReader.open("Packages.gz", &:read)
        assert_equal %w[InRelease Packages Packages.gz Release Release.gpg], Dir.children(".").sort
        # APT must refuse unrelated packages, even from our signed archive.
        data << data.sub("Package: faqieh", "Package: unrequested").split("\n\n").first + "\n\n"
        File.write("Packages", data)
        Zlib::GzipWriter.open("Packages.gz") { it.write(data) }
        Apt.sign_indexes(signer:, key:)
      end
      check_apt(tmp, releases, key)
      File.open(File.join(folder, "InRelease"), "r+") do |file|
        file.write(file.read.sub("Origin: Faqieh", "Origin: Changed").tap { file.rewind })
      end
      refute system("gpgv", "--keyring", key, File.join(folder, "InRelease"), err: File::NULL)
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
    system(env, "apt-get", "update", "--error-on=any", "-qq", exception: true)
    %w[amd64 arm64].each do |arch|
      system(env, "apt-get", "download", "-qq", "faqieh:#{arch}", chdir: tmp, exception: true)
      name = "faqieh_0.0.2_#{arch}.deb"
      assert FileUtils.compare_file(File.join(folder, "download/v0.0.2", name), File.join(tmp, name))
    end
    text, status = Open3.capture2(env, "apt-cache", "policy", "faqieh")
    assert status.success?
    assert_includes text, "Candidate: 0.0.2"
    policy, = Open3.capture2(env, "apt-cache", "policy", "unrequested", "faqieh:arm64")
    assert_includes policy, "Candidate: (none)"
    assert_includes policy, "Candidate: 0.0.2"
  end
end
