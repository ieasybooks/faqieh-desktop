require "minitest/autorun"
require "tmpdir"
require_relative "publication"

class PublicationTest < Minitest::Test
  SHA = "e" * 40
  VERSION = "0.0.2"

  # Exercise the full sequence without a token, a live draft or network access.
  class FakeRelease < Publication
    attr_accessor :tag_sha, :published, :after_upload
    attr_reader :draft, :files, :patch

    def initialize
      super(version: VERSION, sha: SHA, id: "93")
      @draft = {"id" => 93, "draft" => true, "prerelease" => false, "tag_name" => "v#{VERSION}", "target_commitish" => SHA}
      @tag_sha = SHA
      @published = "v0.0.1\n"
    end

    def gh(*args)
      case args
      in ["api", "repos/{owner}/{repo}/releases/93"]
        JSON.generate(draft)
      in ["api", "repos/{owner}/{repo}/git/ref/tags/v0.0.2"]
        JSON.generate({object: {sha: tag_sha}})
      in ["api", "--paginate", "repos/{owner}/{repo}/releases", "--jq", String]
        published
      in ["release", "upload", "v0.0.2", *paths, "--clobber"]
        @files = paths
        draft["assets"] = paths.reverse.map do |file|
          {"name" => File.basename(file), "size" => File.size(file), "digest" => "sha256:#{Digest::SHA256.file(file).hexdigest}", "state" => "uploaded"}
        end
        after_upload&.call(draft["assets"])
      in ["api", "repos/{owner}/{repo}/releases/93", "--method", "PATCH", *fields]
        @patch = fields
      end
    end
  end

  def with_build
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("dist")
        Dir.mkdir("apt")
        @installers = Faqieh::Release.files(VERSION).values
        @aliases = %w[Faqieh-macos-arm64.dmg Faqieh-macos-x86_64.dmg Faqieh-windows-x86_64.exe Faqieh-linux-amd64.deb Faqieh-linux-arm64.deb]
        @installers.zip(@aliases).each do |name, stable|
          File.write("dist/#{name}", name)
          FileUtils.cp("dist/#{name}", "dist/#{stable}")
        end
        %w[codec-sources.tar updates.json].each { File.write("dist/#{it}", it) }
        %w[InRelease Release Release.gpg Packages Packages.gz].each { File.write("apt/#{it}", it) }
        yield FakeRelease.new
      end
    end
  end

  def test_only_the_expected_files_reach_the_draft
    with_build do |release|
      expected = Dir["{dist,apt}/*"].sort
      File.write("dist/unrelated", "extra")
      checksums = release.publish
      assert_equal 17, release.files.size
      assert_equal expected, release.files.sort
      assert_equal expected.map { "#{Digest::SHA256.file(it).hexdigest}  #{File.basename(it)}\n" }.sort, checksums.lines.sort
      assert_equal %w[-F draft=false -f make_latest=true], release.patch
    end
  end

  def test_incomplete_or_stale_local_build
    with_build do |release|
      File.write("dist/#{@aliases.first}", "older")
      assert_raises(RuntimeError) { release.publish }
      FileUtils.cp("dist/#{@installers.first}", "dist/#{@aliases.first}")
      File.unlink("apt/Release.gpg")
      assert_raises(RuntimeError) { release.publish }
      File.symlink("Release", "apt/Release.gpg")
      assert_raises(RuntimeError) { release.publish }
      assert_nil release.files
      assert_nil release.patch
    end
  end

  def test_wrong_release
    {"id" => 42, "draft" => false, "prerelease" => true, "tag_name" => "v0.0.1", "target_commitish" => "main"}.each do |key, value|
      with_build do |release|
        release.draft[key] = value
        assert_raises(RuntimeError) { release.publish }
        assert_nil release.files
        assert_nil release.patch
      end
    end
  end

  def test_remote_bytes_and_tag_must_still_match_before_publishing
    changes = [
      ->(assets) { assets.pop }, ->(assets) { assets << assets.first },
      ->(assets) { assets.first["digest"] = "sha256:incorrect" },
      ->(assets) { assets.first["size"] += 1 }, ->(assets) { assets.first["state"] = "starter" }
    ]
    with_build do |release|
      changes << ->(_) { release.published = "v0.0.3\n" }
      changes << ->(_) { release.tag_sha = "a" * 40 }
      changes << ->(_) { release.draft["draft"] = false }
      changes.each do |change|
        release.published = ""
        release.tag_sha = SHA
        release.after_upload = change
        assert_raises(RuntimeError) { release.publish }
        assert_nil release.patch
      end
    end
  end
end
