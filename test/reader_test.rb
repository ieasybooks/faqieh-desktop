require_relative "test_helper"

class ReaderTest < DesktopTest
  def setup
    super
    @view = Faqieh::View.new(@library, @profile, false)
    item = media(1).merge("title" => 'Lesson {{time}} <reading>', "duration" => 7530)
    item["audio"]["type"] = "audio/mpeg"
    save(item)
  end

  def test_saved_player_declares_its_real_source_and_escapes_slots_only_once
    page = @view.render("/media/1", {"t" => "8000"})
    assert_includes page, 'src="/_desktop/audio/1?v=audio-1" type="audio/mpeg"'
    assert_includes page, 'data-media-player-start-time-value="7530.0"'
    assert_includes page, "Lesson {{time}} &lt;reading&gt;"
    refute_includes page, 'id="transcript-search"'
    refute_includes page, 'id="media-tool-tab-playlist"'
    assert_equal "2:05:30", @view.time(7530)
    assert_equal "0:03", @view.time(3)
  end

  def test_unknown_duration_does_not_discard_a_timed_search_link
    save(media(2).merge("duration"=>nil))
    page = @view.render("/media/2", {"t"=>"90"})
    assert_includes page, 'data-media-player-start-time-value="90.0"'
  end

  def test_transcript_selection_filters_diacritics_and_keeps_the_requested_revision
    @library.index(1, "ar", [segment(7, "بداية"), segment(55, "العِلْم <script> {{{body}}}")], "a")
    refute_includes @view.render("/media/1", {}), 'id="transcript-language"'
    @library.index(1, "en", [segment(2, "Example")], "e")
    page = @view.render("/media/1", {"language" => "en"})
    assert_includes page, 'id="transcript-language"'
    assert_includes page, 'Example'
    assert_includes page, 'data-text-version="e" data-language="en"'
    assert_match(/name="audio_version"[^>]*value="audio-1"|value="audio-1"[^>]*name="audio_version"/, page)
    frame = @view.render("/media/1/transcript_segments", {"language" => "ar", "transcript_revision" => "12", "q" => "علم"})
    assert_includes frame, 'data-transcript-revision="12"'
    assert_includes frame, "<mark>العِلْم</mark> &lt;script&gt; {{{body}}}"
    refute_includes frame, "بداية"
  end

  def test_next_saved_includes_tied_positions_in_media_id_order
    save(media(2))
    items = [2, 1].map { |id| media(id).merge("position" => 3) }
    @library.store_playlist({"id" => 8, "title" => "List", "media" => items}, confirm: true)
    assert_includes @view.render("/media/1", {"list" => "8"}), '/_desktop/media/2?list=8'
    refute_includes @view.render("/media/2", {"list" => "8"}), '/_desktop/media/1?list=8'
  end

  def test_switching_series_changes_the_next_saved_destination
    save(media(2))
    [7, 8].each do |list|
      items = [media(1).merge("position" => 1), media(2).merge("position" => list)]
      @library.store_playlist({"id" => list, "title" => "List #{list}", "media" => items}, confirm: true)
    end
    page = @view.render("/media/1", {"list" => "8"})
    assert_includes page, 'data-custom-select-selected-value="8"'
    assert_includes page, 'data-value="7" data-label="List 7"'
    assert_includes page, '/_desktop/media/2?list=8'
    frame = @view.render("/playlists/7/items", {"current_medium_id" => "1"})
    assert_includes frame, '/_desktop/media/2?list=7'
    assert_includes frame, '>07</bdi>'
  end
end
