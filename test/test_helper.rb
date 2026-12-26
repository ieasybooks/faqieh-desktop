require "minitest/autorun"
require "tmpdir"
require_relative "../packaging/tokenizer"
require_relative "../lib/faqieh/app"

Tokenizer.build

class DesktopTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @profile = Faqieh::Profile.new(@dir)
    @library = Faqieh::Library.new(@profile.library_path)
  end

  def teardown
    @library.close
    @profile.close
    FileUtils.remove_entry(@dir)
  end

  def media(id = 268454)
    {"id" => id, "title" => "Reading <#{id}>", "duration" => 165,
     "transcripts" => {"ar" => "a1", "en" => "e1"}, "speakers" => [], "channels" => [], "audio_version" => "audio-#{id}",
     "audio" => {"url" => "https://files.faqieh.com/test.webm", "type" => "audio/webm", "bytes" => 8,
                 "checksum" => Digest::MD5.base64digest("abcdefgh")}}
  end

  def save(item = media)
    @library.enqueue(item)
    id = item["id"]
    FileUtils.mkdir_p(@library.folder(id))
    File.write(@library.audio(@library.item(id)), "abcdefgh")
    @library.complete(id, Digest::SHA256.hexdigest("abcdefgh"))
    @library.run("UPDATE media SET transcript_failed=0 WHERE id=?", id)
  end

  def segment(start, content)
    {"start_time" => start, "end_time" => start + 4, "content" => content}
  end
end
