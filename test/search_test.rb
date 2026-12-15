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

  def test_adjacent_words_are_highlighted_as_one_phrase
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search/results", {"q"=>"طلب العِلم", "tab"=>"transcript"})
    assert_includes page, "<mark>طلب العلم</mark>"
    assert_equal "<mark>طلب</mark>، <mark>العلم</mark>", view.highlight("طلب، العلم")
  end

  def test_transcript_highlights_follow_the_exact_index_tokens
    @library.index(1, "ar", [segment(20, "كيفية البحث في طلب العلم")], "v2")
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search/results", {"q"=>"في العلم", "tab"=>"transcript"})
    assert_includes page, "كيفية البحث <mark>في</mark> طلب <mark>العلم</mark>"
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
