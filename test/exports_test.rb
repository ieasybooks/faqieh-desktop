require "stringio"
require_relative "test_helper"

class ExportsTest < DesktopTest
  def setup
    super
    save
    @library.index(268454, "en", [segment(56.125, "Knowledge")], "1")
    @library.index(268454, "ar", [segment(130, "طلب العلم")], "1")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path, readonly: true)
    @chosen = []
    choices = @chosen
    directory = @dir
    dialog = Object.new
    dialog.define_singleton_method(:save) do |name|
      choices << name
      File.join(directory, name) unless name.end_with?(".mp3")
    end
    @exports = Faqieh::Exports.new(@library, nil, id: 268454, dialog:)
  end

  def test_clip_takes_the_selected_saved_recording_or_refuses_a_different_one
    output = File.join(@dir, "clip.mp3")
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| output }
    catalog = Object.new
    catalog.define_singleton_method(:manifest) { |*| {"audio_version"=>"new"} }
    export = Faqieh::Exports.new(@library, catalog, id: 268454, dialog:)
    export.define_singleton_method(:clip) { |input, path, *| FileUtils.cp(input, path) }
    data = {"format"=>"mp3", "start"=>40, "end"=>45, "audio_version"=>"audio-268454"}
    assert export.save(data)[:saved]
    assert_equal "abcdefgh", File.binread(output)
    ["old", ""].each do |version|
      assert_raises(Faqieh::Catalog::VersionChanged) { export.save(data.merge("audio_version"=>version)) }
    end
    assert_equal "abcdefgh", File.binread(output)
  end

  def test_clip_rejects_a_replaced_source_even_if_the_saved_filename_is_reused
    output = File.join(@dir, "existing.mp3")
    File.write(output, "original")
    source = @library.audio(@library.saved(268454))
    dialog = Object.new
    dialog.define_singleton_method(:save) do |_|
      File.write(source, "replaced")
      output
    end
    export = Faqieh::Exports.new(@library, nil, id: 268454, dialog:)
    export.define_singleton_method(:clip) { |input, path, *| FileUtils.cp(input, path) }
    data = {"format"=>"mp3", "audio_version"=>"audio-268454", "start"=>1, "end"=>3}
    assert_raises(Faqieh::Catalog::VersionChanged) { export.save(data) }
    assert_equal "original", File.read(output)
  end

  def test_a_remote_clip_checks_the_manifest_before_encoding_or_replacing_the_destination
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    body = "wrong"
    type = "audio/webm"
    audio = {"type" => type, "bytes" => 5, "checksum" => Digest::MD5.base64digest("right"), "url" => "https://files.faqieh.com/file.webm"}
    catalog.define_singleton_method(:manifest) { |*| {"audio" => audio, "title" => "Recording"} }
    catalog.define_singleton_method(:request) do |*, &receive|
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response["Content-Type"] = type if type
      response.define_singleton_method(:read_body) { |&write| write.call(body) }
      receive.call(response)
    end
    output = File.join(@dir, "existing.mp3")
    File.write(output, "original")
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| output }
    export = Faqieh::Exports.new(@library, catalog, id: 999, dialog:)
    encoded = []
    export.define_singleton_method(:clip) { |input, path, *| encoded << File.read(input); FileUtils.cp(input, path) }
    data = {"format"=>"mp3", "start"=>1, "end"=>3}
    assert_raises(Faqieh::Catalog::VersionChanged) { export.save(data) }
    body = "right"
    type = nil
    assert_raises(Faqieh::Catalog::Failure) { export.save(data) }
    audio.delete("checksum")
    type = "audio/mpeg"
    assert_raises(Faqieh::Catalog::Failure) { export.save(data) }
    assert_empty encoded
    assert_equal "original", File.read(output)
    assert_empty Dir[File.join(@dir, ".faqieh-*")]
    type = "audio/webm; codecs=opus"
    assert export.save(data)[:saved]
    assert_equal ["right"], encoded
  end

  def test_remote_export_requires_the_displayed_revision_and_recording
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    requests = []
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response["Content-Type"] = "application/pdf"
    response["X-Faqieh-Audio-Version"] = "replaced"
    response["X-Faqieh-Text-Version"] = "1"
    response.define_singleton_method(:read_body) { |&write| write.call("correction") }
    catalog.define_singleton_method(:request) do |uri, _, &block|
      requests << URI.decode_www_form(uri.query).to_h
      block.call(response)
    end
    output = File.join(@dir, "export")
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| output }
    exports = Faqieh::Exports.new(@library, catalog, id: 268454, dialog:)
    data = {"format"=>"pdf", "language"=>"en", "audio_version"=>"audio-268454", "text_version"=>"1"}
    assert_raises(Faqieh::Catalog::VersionChanged) { exports.save(data) }
    assert_equal ["audio-268454", "1"], requests.last.values_at("audio_version", "text_version")
    refute File.exist?(output)
    response["Content-Type"] = "text/plain"
    response["X-Faqieh-Audio-Version"] = "audio-268454"
    data.merge!("text_version"=>"2", "format"=>"txt")
    assert_raises(Faqieh::Catalog::VersionChanged) { exports.save(data) }
    response["X-Faqieh-Text-Version"] = "2"
    assert exports.save(data)[:saved]
    assert_equal "correction", File.read(output)
    assert_equal "2", requests.last["text_version"]
  end

  def test_an_interrupted_transcript_export_preserves_the_destination
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    output = File.join(@dir, "existing")
    File.write(output, "original")
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| output }
    exports = Faqieh::Exports.new(@library, catalog, id: 268454, dialog:)
    catalog.define_singleton_method(:request) do |uri, _, &block|
      kind = URI.decode_www_form(uri.query).to_h.fetch("format_type")
      type = Faqieh::Exports::MIME.fetch(kind)
      headers = ["HTTP/1.1 200 OK", "Content-Type: #{type}", "Content-Length: 100",
                 "X-Faqieh-Audio-Version: audio-268454", "X-Faqieh-Text-Version: 2"]
      io = Net::BufferedIO.new(StringIO.new(headers.join("\r\n") + "\r\n\r\nshort"))
      response = Net::HTTPResponse.read_new(io)
      response.reading_body(io, true) { block.call(response) }
    end
    %w[txt srt pdf].each do |format|
      assert_raises(EOFError) do
        exports.save({"format"=>format, "language"=>"en", "audio_version"=>"audio-268454", "text_version"=>"2"})
      end
      assert_equal "original", File.read(output)
      assert_empty Dir[File.join(@dir, ".faqieh-*")]
    end
  end

  def test_interrupted_search_export_does_not_ask_for_a_destination
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    catalog.define_singleton_method(:request) { |*| raise EOFError }
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| raise "Unexpected dialog" }
    exports = Faqieh::Exports.new(@library, catalog, id: nil, dialog:)
    assert_raises(EOFError) { exports.search("/en/search/export.xlsx?q=media") }
  end

  def test_live_search_export_uses_the_native_save_dialog_and_only_the_site_endpoint
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    output = File.join(@dir, "search.xlsx")
    dialog = Object.new
    dialog.define_singleton_method(:save) { |_| output }
    exports = Faqieh::Exports.new(@library, catalog, id: nil, dialog:)
    assert_raises(ArgumentError) { exports.search("//other.test/en/search/export.xlsx") }
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response["Content-Type"] = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    response.define_singleton_method(:read_body) { |&write| write.call("sheet") }
    catalog.define_singleton_method(:request) do |uri, _, &block|
      raise unless uri.to_s == "https://faqieh.com/en/search/export.xlsx?q=media"
      block.call(response)
    end
    assert exports.search("/en/search/export.xlsx?q=media")[:saved]
    assert_equal "sheet", File.read(output)
  end

  def test_read_only_exports_use_selected_language_and_timestamps
    @exports.save({"format"=>"srt","language"=>"en"})
    @exports.save({"format"=>"txt","language"=>"ar"})
    assert_equal "\uFEFF1\n00:00:56,125 --> 00:01:00,125\nKnowledge\n", File.read(File.join(@dir,"Reading 268454.srt"))
    assert_equal "\uFEFFطلب العلم", File.read(File.join(@dir,"Reading 268454.txt"))
  end

  def test_local_export_uses_the_displayed_text_even_with_an_unversioned_recovery_file
    path = @library.transcript(268454, "en")
    File.rename(path, File.join(@library.folder(268454), "transcript.en.json"))
    assert @exports.save({"format"=>"txt", "language"=>"en", "text_version"=>"1"})[:saved]
    assert_equal "\uFEFFKnowledge", File.read(File.join(@dir,"Reading 268454.txt"))
  end

  def test_withdrawn_text_cannot_be_exported_from_a_leftover_file
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    @library.run("DELETE FROM transcripts WHERE language='en'")
    dialog = Object.new
    output = File.join(@dir, "withdrawn.srt")
    dialog.define_singleton_method(:save) { |_| output }
    exports = Faqieh::Exports.new(@library, nil, id: 268454, dialog:)
    assert_raises(Faqieh::Catalog::Failure) { exports.save({"format"=>"srt","language"=>"en"}) }
    refute File.exist?(output)
  end

  def test_failure_preserves_the_selected_file_and_limits_arabic_filename_bytes
    path = File.join(@dir,"old.mp3")
    File.write(path,"existing")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    @library.update_metadata(media.merge("duration"=>nil, "title"=>"ع"*150))
    chosen = @chosen
    dialog = Object.new
    dialog.define_singleton_method(:save) { |name| chosen << name; path }
    exporter = Faqieh::Exports.new(@library, nil, id: 268454, dialog:, ffmpeg: File.join(@dir, "absent"))
    assert_raises(IOError) { exporter.save({"format"=>"mp3","start"=>56,"end"=>64,"duration"=>161}) }
    assert_operator @chosen.first.bytesize, :<=, 255
    assert @chosen.first.valid_encoding?
    assert @chosen.first.end_with?("-0-56-1-04.mp3")
    assert_equal "existing", File.read(path)
  end

  def test_legacy_metadata_uses_the_title_and_falls_back_to_the_id_for_blank_names
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    captured = @chosen
    dialog = Object.new
    dialog.define_singleton_method(:save) { |name| captured << name; nil }
    ["...طلب / العلم... ", "..."].each do |title|
      @library.update_metadata(media.merge("title" => title, "filename" => "old"))
      Faqieh::Exports.new(@library, nil, id: 268454, dialog:).save({"format" => "txt", "language" => "ar"})
    end
    assert_equal ["طلب العلم.txt", "transcript-268454.txt"], captured
  end

  def test_cancel_in_save_as_and_invalid_ranges_leave_no_output
    data = {"format"=>"mp3","start"=>56,"end"=>130}
    assert @exports.save(data)[:canceled]
    assert_raises(ArgumentError) { @exports.save(data.merge("end"=>55)) }
    assert_raises(ArgumentError) { @exports.save(data.merge("end"=>500)) }
    assert_equal ["Reading 268454-0-56-2-10.mp3"], @chosen
    assert_empty Dir[File.join(@dir,"*.mp3")]
  end
end
