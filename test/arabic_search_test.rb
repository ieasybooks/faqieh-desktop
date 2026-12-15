require_relative "test_helper"
require_relative "search_trial/candidate"

class ArabicSearchTest < DesktopTest
  def setup
    super
    @view = Faqieh::View.new(@library, @profile, false)
    save(media(1))
  end

  def index(*texts, id: 1, language: "ar")
    rows = texts.map.with_index { |body, i| segment(i * 5, body) }
    @library.index(id, language, rows, "1")
  end

  def trial(query, params = {}) = SearchTrial::Candidate.new(@library, query, params)
  def bodies(query, params = {}) = trial(query, params).results(0).map { it["body"] }

  def test_two_occurrences_in_one_timed_passage_with_original_spelling
    body = "حِفْظُ الْقُرْآنِۖ <&> حـفظ القرآن"
    @library.index(1, "ar", [segment(164.134, body), segment(190, "حفظ القرية في قرون")], "1")
    assert_empty @library.search("حفظ قرآن")
    search = trial("حفظ قرآن")
    rows = search.results(0)
    assert_equal [[1, "ar", 164.134]], rows.map { it.values_at("media_id", "language", "start") }
    assert_equal "<mark>حِفْظُ الْقُرْآنِۖ</mark> &lt;&amp;&gt; <mark>حـفظ القرآن</mark>", search.highlight(@view, rows.first)
    %w[القرية قرون].each { assert_equal ["حفظ القرية في قرون"], bodies(it) }
    assert_equal [body], bodies('حفظ "قرآن" * ()')
    assert_equal [body], bodies("حـفظ قُرْآنٍ")
    assert_equal [body], bodies("حفظ قران")
  end

  def test_disjoint_passages_and_unapproved_suffixes_never_supply_a_term
    index("حفظ", "القرآن", "طلبه للعلم", "طلب العلم", "طلب للعلم", "وفقه الله", "فقيه")
    assert_empty bodies("حفظ قرآن")
    assert_equal ["طلب العلم", "طلب للعلم"].sort, bodies("طلب علم").sort
    assert_empty bodies("فقه")
  end

  def test_approved_pairs_in_both_directions_and_similar_unrelated_words
    pairs = {
      "وضوء" => "الضوء", "واجب" => "أجب", "وجوب" => "جوب", "فقه" => "وفقه الله",
      "نبي" => "بني", "سنة" => "سن", "إيمان" => "إيمانه", "بيع" => "البيعة",
      "ولاية" => "ولا", "ذبح" => "الذبحة", "قرآن" => "قرون"
    }
    pairs.each do |noun, unrelated|
      article = "ال#{noun}"
      index(noun, article, unrelated)
      assert_equal [noun, article], bodies(noun), noun
      assert_equal [article, noun], bodies(article), article
      assert_equal [unrelated], bodies(unrelated), unrelated
    end
    index("فضل حج", "فضل الحج", "حجة")
    assert_equal ["فضل حج", "فضل الحج"], bodies("فضل حج")
    refute trial("حج").expanded?
  end

  def test_hamza_is_checked_before_folding_and_ambiguous_reverse_forms_are_omitted
    {"إلهام" => ["هام", "الهام"], "إلحاد" => ["حادّ", "الحادّ"]}.each do |word, (other, folded)|
      index(word, "ال#{word}", other, folded)
      assert_equal [word, folded], @library.search(word).map { it["body"] } # Inherited ambiguity
      assert_equal [word, folded, "ال#{word}"], bodies(word)
      assert_equal ["ال#{word}"], bodies("ال#{word}")
      assert_equal [other], bodies(other)
      assert_equal [word, folded], bodies(folded)
    end
  end

  def test_negative_phrases_promote_adjacency_and_keep_unrelated_clauses_on_A_only
    %w[يجوز يصح].each do |verb|
      literal = "لا #{verb} البيع إلا بشروط"
      loose = "لا أدري هل #{verb}"
      index(loose, "ولا #{verb}", "فلا #{verb}", literal, verb, "ولا أعلم هل #{verb}", "ولا #{verb} البيع")
      query = "لا #{verb}"
      assert_includes @library.search(query).map { it["body"] }, loose
      rows = bodies(query)
      assert_equal literal, rows.first
      assert_equal ["ولا #{verb}", "فلا #{verb}", "ولا #{verb} البيع"].sort, rows[1..-2].sort
      assert_equal loose, rows.last
      assert_equal [literal, "ولا #{verb} البيع"], bodies("#{query} البيع")
    end
    index("ولا أدري <فَلَا يَصِحُّ> ولا عذر")
    search = trial("لا يصح")
    assert_equal "ولا أدري &lt;<mark>فَلَا يَصِحُّ</mark>&gt; ولا عذر", search.highlight(@view, search.results(0).first)
    index("لا أدري هل يجوز", "لا أعلم ولا يجوز ذلك", "لا يجوز")
    assert_equal ["لا يجوز", "لا أعلم ولا يجوز ذلك", "لا أدري هل يجوز"], bodies("لا يجوز")
  end

  def test_unchanged_formulas_particles_mixed_scripts_and_duplicate_terms
    index("لا إله إلا الله", "إله إلا الله", "صلى الله عليه وسلم", "صلى الله وسلم", "له", "الله", "لهم", "اللهم",
      "بالله", "ولا", "لا العلم", "العلم ٢", "العلم 2", "العلم test", "علم", "القرآن", "أحمد")
    ["لا إله إلا الله", "صلى الله عليه وسلم", "ﷺ", "له", "الله", "لهم", "اللهم", "بالله", "لا علم",
     "لم يطلب علم", "علم ٢", "علم 2", "علم test", "علم OR قران", "علم علم", "علم العلم", "أحمد", "ولا"].each do |query|
      refute trial(query).expanded?, query
      assert_equal @library.search(query), trial(query).results(0), query
    end
    query = "طلب علم فصل درس باب كتاب جمع مقدم بحث عمل حديث مثال"
    assert trial(query).expanded?
    refute trial("#{query} test").expanded?
    refute trial("#{' ' * 160}علم").expanded?
  end

  def test_other_tabs_and_non_arabic_passages
    index("الفقه")
    index("فقه", "الفقه", language: "en")
    assert_equal [["en", "فقه"], ["ar", "الفقه"]], trial("فقه").results(0).map { it.values_at("language", "body") }
    %w[media playlists speakers channels].each do |tab|
      options = {"tab" => tab}
      refute trial("فقه", options).expanded?
      assert_equal Faqieh::Search.new(@library, "فقه", options).results(0), trial("فقه", options).results(0)
    end
  end

  def test_cutoff_lookahead_and_paging_do_not_duplicate_results
    [0, 1, 9, 10, 19, 20, 21].each do |n|
      exact = Array.new(n) { "طلب علم العلم #{it}" } # Both spellings in each exact result.
      added = Array.new(27) { "طلب العلم #{it}" }
      index(*exact, *added)
      search = trial("طلب علم")
      assert_equal n < 20, search.expanded?
      rows = search.results(0, limit: 100)
      assert_equal n < 20 ? n + 27 : n, rows.size
      assert_equal exact.sort, rows.take(n).map { it["body"] }.sort
      assert_equal rows.size, rows.uniq { it["id"] }.size
      assert_equal @library.search("طلب علم"), rows if n >= 20
      paged = (0...rows.size).step(10).flat_map do |offset|
        page = trial("طلب علم").results(offset, limit: 11)
        assert_equal rows[offset, 11], page
        page.take(10)
      end
      assert_equal rows, paged
    end
  end

  def test_eligibility_uses_all_filters_before_omitting_a_facet
    records = (2..4).map do |id|
      row = media(id).merge("duration"=>60 * id, "published_at"=>"202#{id}-01-01", "position"=>id,
        "speakers"=>[{"id"=>id,"name"=>"Speaker #{id}"}], "channels"=>[{"id"=>id,"name"=>"Channel #{id}"}])
      save(row)
      index(*(id == 2 ? Array.new(20, "علم") : ["العلم"]), id:)
      row
    end
    @library.store_playlist({"id"=>8, "title"=>"درس", "media"=>records.drop(1)}, confirm: true)
    @library.run("UPDATE media SET saved_at=NULL WHERE id=4")
    assert_equal [2], trial("علم").choices("speakers").map { it["id"] }
    {"speaker_ids[]" => "3", "channel_ids[]" => "3", "playlist_ids[]" => "8",
     "duration_min" => "180", "published_from" => "2023-01-01"}.each do |key, value|
      scoped = trial("علم", key => value)
      assert scoped.expanded?, key
      assert_equal [3], scoped.results(0).map { it["media_id"] }
    end
    scoped = trial("علم", "speaker_ids[]" => "3")
    assert_equal [2, 3], scoped.choices("speakers").map { it["id"] }
    assert_equal [3], scoped.choices("channels").map { it["id"] }
    assert_equal [8], scoped.choices("playlists").map { it["id"] }
    assert_empty bodies("علم", "speaker_ids[]" => "3", "duration_max" => "179")
    assert_empty bodies("علم", "speaker_ids[]" => "3", "published_to" => "2022-12-31")
  end

  def test_explicit_sort_beats_relevance_and_restore_keeps_stable_exact_order
    index("علم مع طلب", "طلب علم مع تفصيل مطول")
    save(media(2).merge("duration"=>10, "published_at"=>"2025-01-01"))
    index("طلب العلم", id: 2)
    assert_equal ["طلب علم مع تفصيل مطول", "علم مع طلب", "طلب العلم"], bodies("طلب علم")
    %w[shortest newest].each { assert_equal "طلب العلم", bodies("طلب علم", "sort"=>it).first }
    params = {"through"=>"1"}
    assert_equal ["علم مع طلب"], bodies("طلب علم", params)
    @library.run("INSERT INTO rebuild VALUES(1, 'en')")
    refute trial("طلب علم").expanded?
    assert_equal @library.search("طلب علم"), trial("طلب علم").results(0)
  end
end
