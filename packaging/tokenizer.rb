require "digest"
require "fileutils"
require "tmpdir"
require_relative "../lib/faqieh/arabic_index"

# Build the unmodified upstream extension with its pinned headers. The running
# app supplies SQLite's API, including FTS5, on all five package targets.
module Tokenizer
  REVISION = Faqieh::ArabicIndex::REVISION
  SHA256 = "53654eaac59cefdd38eaabed4905c5add07f2b8c471a647d2cc018bbeee87551"
  CACHE = File.expand_path("../build", __dir__)

  def self.fingerprint(target)
    [REVISION, SHA256, RUBY_PLATFORM, Digest::SHA256.file(__FILE__).hexdigest, Digest::SHA256.file(target).hexdigest].join(" ")
  end

  def self.build(force: false)
    FileUtils.mkdir_p(CACHE)
    archive = File.join(CACHE, "sqlite-tokenizer-ar-#{REVISION}.tar.gz")
    target = Faqieh::ArabicIndex::EXTENSION
    stamp = File.join(CACHE, "tokenizer.sha256")
    return if !force && File.file?(target) && File.file?(stamp) && File.read(stamp) == fingerprint(target)

    Dir.mktmpdir("tokenizer-", CACHE) do |dir|
      unless File.file?(archive) && Digest::SHA256.file(archive).hexdigest == SHA256
        download = File.join(dir, "source.tar.gz")
        system("curl", "--fail", "--location", "--retry", "3", "--proto", "=https", "-o", download,
               "https://codeload.github.com/yshalsager/sqlite-tokenizer-ar/tar.gz/#{REVISION}", exception: true)
        raise "Tokenizer checksum mismatch" unless Digest::SHA256.file(download).hexdigest == SHA256
        File.rename(download, archive)
      end
      system("tar", "-xf", "../#{File.basename(archive)}", "--strip-components=1",
             "sqlite-tokenizer-ar-#{REVISION}/tokenizer/src", "sqlite-tokenizer-ar-#{REVISION}/vendor/sqlite",
             chdir: dir, exception: true)
      flags = if Gem.win_platform?
        devkit = ENV["RI_DEVKIT"]
        gcc = File.join(devkit, "ucrt64/bin/gcc.exe") if devkit
        [gcc && File.file?(gcc) ? gcc : "gcc", "-shared", "-static-libgcc"]
      elsif RUBY_PLATFORM.include?("darwin")
        %w[cc -dynamiclib -fPIC]
      else
        %w[cc -shared -fPIC]
      end
      binary = File.basename(target)
      system(*flags, "-O2", "-Ivendor/sqlite", "tokenizer/src/sqlite_tokenizer_ar.c", "-o", binary, "-lm",
             chdir: dir, exception: true)
      FileUtils.mkdir_p(File.dirname(target))
      File.rename(File.join(dir, binary), target)
      File.write(stamp, fingerprint(target))
    end
  end
end

Tokenizer.build if $PROGRAM_NAME == __FILE__
