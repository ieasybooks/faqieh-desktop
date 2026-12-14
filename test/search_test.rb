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
    assert_equal [3,64], search.choices("speakers", pinned: true).map { it["id"] }
    assert_equal [2,3], search.choices("speakers", after: 1).map { it["id"] }
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search", {"q"=>"علم", "speaker_ids[]"=>"64"})
    assert_includes page, "value=\"64\" selected"
    refute_includes page, "أَحْمَد 3"
  end

  def test_online_scope_and_gap_navigation
    view = Faqieh::View.new(@library, @profile, true)
    page = view.render("/search", {"q"=>"أحمد","tab"=>"transcript","speaker_ids[]"=>"2,3","sort"=>"oldest"})
    url = URI(CGI.unescapeHTML(page[%r{href="(/ar/search/page[^"]+)"},1]))
    query = URI.decode_www_form(url.query)
    assert_equal ["2","3"], query.filter_map { |key, value| value if key == "speaker_ids[]" }
    assert_includes query, ["sort", "oldest"]
    media = view.render("/media/1", {"list"=>"4"})
    assert_includes media, "التالي على الجهاز · ٥"
    assert_includes media, "/_desktop/media/2?list=4"
  end
end
