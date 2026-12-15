require_relative "test_helper"

class LibraryTest < DesktopTest
  def test_library_can_reopen_without_a_profile_and_preserves_both_languages
    save
    @library.index(268454, "ar", [segment(56, "أَحْمَد"), segment(130, "طلب العلم")], "ar1")
    @library.index(268454, "en", [segment(77, "Knowledge")], "en1")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path, readonly: true)
    assert_equal "media/000/268/454", Faqieh::Library.media_path(268454)
    refute_equal Faqieh::Library.media_path(1234567890), Faqieh::Library.media_path(123456789)
    {"أحمد" => 56, "احمد" => 56, "طلب العِلم" => 130, "knowledge" => 77}.each do |term, time|
      assert_equal [time], @library.search(term).map { it["start"] }
    end
    view = Faqieh::View.new(@library, @profile, false)
    assert_includes view.render("/search/results", {"q" => "احمد".b}), "<mark>أَحْمَد</mark>"
    page = view.render("/media/268454", {"language" => "ar".b})
    assert_includes page, "أَحْمَد"
    assert_includes page, "Reading &lt;268454&gt;"
  end

  def test_replacing_a_transcript_removes_old_matches_and_keeps_original_spelling
    save
    @library.index(268454, "ar", [segment(0, "قديم")], "1")
    @library.index(268454, "ar", [segment(5, "جَدِيد")], "2")
    assert_empty @library.search("قديم")
    assert_equal "جَدِيد", @library.search("جديد").first["body"]
  end
end
