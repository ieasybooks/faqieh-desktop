require_relative "test_helper"

class SearchTest < DesktopTest
  def setup
    super
    rows = (1..3).map do |id|
      row = media(id).merge("duration"=>id * 60,"title"=>"العِلْم #{id}",
        "position"=>id == 2 ? 5 : id,"published_at"=>"202#{id}-12-01",
        "speakers"=>[{"id"=>id,"name"=>"أَحْمَد #{id}"}],"channels"=>[{"id"=>5,"name"=>"Channel"}])
      save(row)
      @library.index(id, "ar", [segment(56,"أَحْمَد"),segment(130,"طلب العلم")], "v")
      row
    end
    @library.store_playlist({"id"=>4,"title"=>"رحلة","media"=>rows.take(2)},confirm:true)
  end

  def results(tab, term, opts = {})
    Faqieh::Search.new(@library, term, opts.merge("tab"=>tab)).results(0)
  end

  def test_partial_pages_remember_seen_passages_when_durations_change
    (4..19).each do |id|
      save(media(id).merge("duration" => id))
      @library.index(id, "en", [segment(2, "Restored")], "v")
    end
    cutoff = @library.first("SELECT max(id) AS last FROM passages")["last"]
    search = Faqieh::Search.new(@library, "Restored", {"sort" => "shortest", "through" => cutoff})
    first = search.page(0).take(10)
    16.times { @library.start_search }
    @library.index(3, "en", [segment(4, "Restored")], "v")
    @library.update_metadata(media(4).merge("duration" => 90))
    @library.update_metadata(media(19).merge("duration" => 1))
    assert_equal (4..19).to_a, (first + search.page(10)).map { it["media_id"] }.sort
    512.times { @library.start_search }
    assert_raises(Faqieh::Search::Expired) { search.page(10) }
    page = Faqieh::View.new(@library, @profile, true).render("/search/results", search.params.merge("page"=>"2", "q"=>"Restored"))
    assert_includes page, "global-search#retry"
  end

  def test_connected_timed_results_stay_with_the_saved_recording
    view = Faqieh::View.new(@library, @profile, true)
    page = CGI.unescapeHTML(view.render("/search/results", {"q"=>"العلم"}))
    assert_includes page, "/_desktop/media/1?t=130.0&panel=transcript&language=ar&v=audio-1"
    assert_raises(WEBrick::HTTPStatus::NotFound) { view.render("/media/1", {"v"=>"other"}) }
  end

  def test_adjacent_words_are_highlighted_as_one_phrase
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search/results", {"q"=>"طلب العِلم", "tab"=>"transcript"})
    assert_includes page, "<mark>طلب العلم</mark>"
    assert_equal "<mark>طلب</mark>، <mark>العلم</mark>", view.highlight("طلب، العلم")
  end

  def test_transcript_highlights_only_terms_kept_by_the_tokenizer
    @library.index(1, "ar", [segment(20, "كيفية البحث في طلب العلم")], "v2")
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search/results", {"q"=>"في العلم", "tab"=>"transcript"})
    assert_includes page, "كيفية البحث في طلب <mark>العلم</mark>"
  end

  def test_filters_sort_tab_and_time
    found = results("transcript", "طلب العِلم", "sort"=>"longest", "channel_ids[]"=>"5", "speaker_ids[]"=>"1,2,3",
                    "published_to"=>"2022-12-02","playlist_ids[]"=>"4")
    assert_equal [[2,130],[1,130]], found.map { it.values_at("media_id","start") }
    assert_equal [2], results("media", "العلم", "duration_min"=>"120","duration_max"=>"150").map { it["id"] }
    assert_equal 3, results("speakers","احمد").size
    assert_equal "Channel", results("channels","CHANNEL").first["title"]
    assert_equal [4], results("playlists","رحلة","speaker_ids[]"=>"2").map { it["id"] }
    assert_empty results("playlists","رحلة","speaker_ids[]"=>"3")
  end

  def test_inactive_filters_keep_selected_ids_without_rendering_entire_lists
    search = Faqieh::Search.new(@library, "", {"speaker_ids[]"=>"3,64"})
    assert_equal [["3","أَحْمَد 3"],["64","#64"]], search.pinned("speakers")
    assert_equal [2,3], search.choices("speakers", offset: 1).map { it["id"] }
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search", {"q"=>"علم", "speaker_ids[]"=>"64"})
    assert_includes CGI.unescapeHTML(page), '["64","#64"]'
    refute_includes page, "أَحْمَد 3"
  end

  def test_a_new_higher_ranked_transcript_does_not_shift_the_next_page
    @library.index(1, "en", Array.new(12) { segment(it, "Sample excerpt") }, "e")
    view = Faqieh::View.new(@library, @profile, false)
    first = view.render("/search/results", {"q"=>"Sample"})
    lazy = URI(CGI.unescapeHTML(first[%r{src="(/_desktop/search/results[^"]+)"},1]))
    @library.index(2, "en", [segment(40, "Sample Sample Sample")], "new")
    second = view.render("/search/results", URI.decode_www_form(lazy.query).to_h)
    assert_equal 2, second.scan('data-search-result-kind="transcript"').size
    assert_includes second, "?t=10.0"
    refute_includes second, "?t=9.0"
    assert_includes view.render("/search/results", {"q"=>"Sample"}), "/_desktop/media/2?"
  end

  def test_partial_index_pages_keep_filters_language_and_order_until_refresh
    @library.index(1, "en", Array.new(16) { segment(it, "Sample excerpt") }, "e")
    @library.set("rebuilding", 2)
    @library.run("INSERT INTO rebuild VALUES(2,'en')")
    view = Faqieh::View.new(@library, @profile, false)
    params = {"q"=>"Sample", "speaker_ids[]"=>"1,2", "_search_request"=>"test&one"}
    first = view.render("/search/results", params)
    assert_includes first, 'data-search-request="test&amp;one"'
    assert_includes first, 'data-indexed="1"'
    assert_includes first, "١ من ٢"
    assert_equal 10, first.scan('data-search-result-kind="transcript"').size
    href = CGI.unescapeHTML(first[%r{href="(/_desktop/media/1[^"]+)"},1])
    assert_equal "en", URI.decode_www_form(URI(href).query).to_h.fetch("language")
    lazy = URI(CGI.unescapeHTML(first[%r{src="(/_desktop/search/results[^"]+)"},1]))
    args = URI.decode_www_form(lazy.query).group_by(&:first).transform_values { |rows| rows.map(&:last).join(",") }
    assert_equal "1,2", args.fetch("speaker_ids[]")
    @library.index(2, "en", Array.new(30) { segment(it, "Sample") }, "new")
    second = view.render(lazy.path.delete_prefix("/_desktop"), args)
    assert_equal 6, second.scan('data-search-result-kind="transcript"').size
    refute_includes second, "/_desktop/media/2?"
    fresh = view.render("/search/results", params.merge("sort" => "longest"))
    assert_includes fresh, "/_desktop/media/2?"
    refute_includes fresh, "data-indexed"
  end

  def test_new_nonmatching_text_cannot_repeat_page_one_by_changing_rank
    [["en", "alpha", "beta"], ["ar", "علم", "حديث"]].each do |lang, a, b|
      text = [a, b].flat_map { |word| Array.new(10, "#{a} #{b} " + ([word] * 4).join(" ")) }
      @library.index(1, lang, text.each_with_index.map { |body, i| segment(i, body) }, "original")
      params = {}
      query = "#{a} #{b}"
      search = Faqieh::Search.new(@library, query, params)
      expected = search.results(0).map { it["id"] }
      assert_equal 20, expected.size
      first = search.page(0).take(10).map { it["id"] }
      @library.index(2, lang, Array.new(100) { segment(it, a) }, "new")
      second = Faqieh::Search.new(@library, query, params).page(10).map { it["id"] }
      assert_equal expected.sort, (first + second).sort
    end
  end

  def test_newly_saved_media_wait_for_the_next_search
    12.times { save(media(it + 10)) }
    params = {"tab"=>"media"}
    search = Faqieh::Search.new(@library, "reading", params)
    expected = search.results(0).map { it["id"] }
    first = search.page(0).take(10).map { it["id"] }
    save(media(99))
    second = Faqieh::Search.new(@library, "reading", params.transform_values(&:to_s)).page(10)
    assert_equal expected, first + second.map { it["id"] }
    assert_includes results("media", "reading").map { it["id"] }, 99
  end

  def test_facets_follow_the_media_behind_matches_and_ignore_their_own_selection
    search = Faqieh::Search.new(@library, "العلم", {"speaker_ids[]"=>"1", "playlist_ids[]"=>"4"})
    assert_equal [1,2], search.choices("speakers").map { it["id"] }
    assert_equal [4], search.choices("playlists").map { it["id"] }
    by_list = Faqieh::Search.new(@library, "رحلة", {"tab"=>"playlists", "term"=>"2"})
    assert_equal [2], by_list.choices("speakers").map { it["id"] }
  end

  def test_online_scope_and_gap_navigation
    view = Faqieh::View.new(@library, @profile, true)
    page = view.render("/search", {"q"=>"أحمد","tab"=>"transcript","speaker_ids[]"=>"2,3","sort"=>"oldest"})
    url = URI(CGI.unescapeHTML(page[%r{href="(/ar/search/page[^"]+)"},1]))
    query = URI.decode_www_form(url.query)
    assert_equal ["2","3"], query.filter_map { |key, value| value if key == "speaker_ids[]" }
    assert_includes query, ["sort", "oldest"]
    media = view.render("/media/1", {"list"=>"4"})
    assert_includes media, "التالي على الجهاز (05)"
    assert_includes media, "/_desktop/media/2?list=4"
  end
end
