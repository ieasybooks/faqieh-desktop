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
    @exports = Faqieh::Exports.new(@library, nil, dialog:)
  end

  def test_read_only_exports_use_selected_language_and_timestamps
    @exports.save({"id"=>268454,"format"=>"srt","language"=>"en"})
    @exports.save({"id"=>268454,"format"=>"txt","language"=>"ar"})
    assert_equal "\uFEFF1\n00:00:56,125 --> 00:01:00,125\nKnowledge\n", File.read(File.join(@dir,"Reading.srt"))
    assert_equal "\uFEFFطلب العلم", File.read(File.join(@dir,"Reading.txt"))
  end

  def test_failure_preserves_the_selected_file_and_limits_arabic_filename_bytes
    path = File.join(@dir,"old.mp3")
    File.write(path,"existing")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    @library.update_metadata(media.merge("duration"=>nil, "filename"=>"ع"*150))
    chosen = @chosen
    dialog = Object.new
    dialog.define_singleton_method(:save) { |name| chosen << name; path }
    exporter = Faqieh::Exports.new(@library, nil, dialog:, ffmpeg: File.join(@dir, "absent"))
    assert_raises(IOError) { exporter.save({"id"=>268454,"format"=>"mp3","start"=>56,"end"=>64,"duration"=>161}) }
    assert_operator @chosen.first.bytesize, :<=, 255
    assert @chosen.first.valid_encoding?
    assert @chosen.first.end_with?("-0-56-1-04.mp3")
    assert_equal "existing", File.read(path)
  end

  def test_cancel_in_save_as_and_invalid_ranges_leave_no_output
    data = {"id"=>268454,"format"=>"mp3","start"=>56,"end"=>130}
    assert @exports.save(data)[:canceled]
    assert_raises(ArgumentError) { @exports.save(data.merge("end"=>55)) }
    assert_raises(ArgumentError) { @exports.save(data.merge("end"=>500)) }
    assert_equal ["Reading-0-56-2-10.mp3"], @chosen
    assert_empty Dir[File.join(@dir,"*.mp3")]
  end
end
