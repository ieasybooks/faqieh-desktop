require_relative "test_helper"

class ArabicSearchTest < DesktopTest
  # An old build writes passages without loading or maintaining the extra FTS table.
  class StandardLibrary < Faqieh::Library
    private def load_tokenizer = false
  end

  def setup
    super
    save(media(1))
    @view = Faqieh::View.new(@library, @profile, false)
  end

  def index(*texts, id: 1, language: "ar")
    rows = texts.map.with_index { |body, i| segment(i * 5, body) }
    @library.index(id, language, rows, "1")
  end

  def reopen(klass = Faqieh::Library, readonly: false)
    @library.close
    @library = klass.new(@profile.library_path, readonly:)
  end

  def search(query, params = {}) = Faqieh::Search.new(@library, query, params)
  def bodies(query, params = {}) = search(query, params).results(0).map { it["body"] }

  def verify_indexes
    %w[arabic_search search].each do |table|
      @library.run("INSERT INTO #{table}(#{table},rank) VALUES ('integrity-check',1)")
    end
    assert_equal ["ok"], @library.first("PRAGMA integrity_check").values
    assert_empty @library.run("PRAGMA foreign_key_check")
  end

  def test_highlights_the_indexed_words_and_preserves_timing_and_original_text
    body = "حِفْظُ الْقُرْآنِۖ <&> حـفظ القرآن"
    @library.index(1, "ar", [segment(164.134, body), segment(190, "حفظ"), segment(195, "القرآن")], "1")
    expected = "<mark>حِفْظُ الْقُرْآنِۖ</mark> &lt;&amp;&gt; <mark>حـفظ القرآن</mark>"
    ["حفظ قرآن", 'حفظ "قرآن" * ()', "حـفظ قُرْآنٍ", "حفظ قران"].each do |query|
      rows = @library.search(query)
      assert_equal [[1, "ar", 164.134]], rows.map { it.values_at("media_id", "language", "start") }
      assert_equal expected, @view.highlight_passage(rows.first)
    end
    html = @view.render("/search/results", {"q"=>"حفظ قرآن"})
    assert_includes html, expected
    assert_includes html, "/_desktop/media/1?t=164.134&amp;panel=transcript&amp;language=ar"
    frame = @view.render("/media/1/transcript_segments", {"q"=>"حفظ قرآن"})
    assert_includes frame, expected
    assert_equal 1, frame.scan("<mark>حِفْظُ").size
  end

  def test_a_match_inside_a_ligature_preserves_the_original_grapheme
    index("قال ﷺ")
    assert_equal "قال <mark>ﷺ</mark>", @view.highlight_passage(@library.search("الله").first)
  end

  def test_stock_stems_stopwords_and_digit_folding
    index("القرآن", "القرية", "قرون", "طلب العلم ١٤٤٦", "علم", "بعد")
    %w[قرآن القرية قرون].each { assert_equal %w[القرآن القرية قرون], bodies(it) }
    assert_equal "<mark>القرية</mark>", @view.highlight_passage(@library.search("قرآن")[1])
    assert_equal ["طلب العلم ١٤٤٦"], bodies("طلب علم 1446")
    assert_equal bodies("علم"), bodies("في العلم")
    assert_empty bodies("في")
    assert_empty bodies("في بعد")
    assert_empty bodies("بعد")
    assert_empty bodies(" " * 160 + "علم")
  end

  def test_query_and_passage_use_the_same_numeric_and_word_boundaries
    index("الآية 2:255", "الساعة 10:30 صباحا", "الوقت ١١:٢٠", "طلب، العلم")
    index("ratio 3.5", "1,000 people", "don't worry 2 times", "a 2 and a 255", language: "en")
    {"2:255"=>"الآية 2:255", "١١:٢٠"=>"الوقت ١١:٢٠", "10:30"=>"الساعة 10:30 صباحا",
     "3.5"=>"ratio 3.5", "٣.٥"=>"ratio 3.5", "1,000"=>"1,000 people", "don't 2"=>"don't worry 2 times",
     "طلب،العلم"=>"طلب، العلم", 'في "2:255" * ()'=>"الآية 2:255"}.each do |query, body|
      assert_equal [body], bodies(query), query
    end
    assert_equal "الساعة <mark>10:30</mark> صباحا", @view.highlight_passage(@library.search("10:30").first)
    assert_equal "<mark>don&#39;t</mark> worry <mark>2</mark> times", @view.highlight_passage(@library.search("don't 2").first)
    assert_equal ["الآية 2:255"], bodies("الآية\x002:255")
    assert_empty bodies('2:255" OR "3.5')
  end

  def test_find_keeps_partial_words_and_stopwords_with_and_without_the_arabic_index
    index("فضل العلم", "العلماء", "في المسجد")
    [Faqieh::Library, StandardLibrary].each do |klass|
      reopen(klass)
      view = Faqieh::View.new(@library, @profile, false)
      partial = view.render("/media/1/transcript_segments", {"q"=>"الع"})
      assert_includes partial, "<mark>العلم</mark>"
      assert_includes partial, "<mark>العلماء</mark>"
      assert_includes view.render("/media/1/transcript_segments", {"q"=>"في"}), "<mark>في</mark>"
    end
  end

  def test_finds_only_the_selected_transcript_and_leaves_catalog_search_alone
    index("فضل العلم <b> & {{name}}", "الدرس")
    index("العلم", language: "en")
    save(media(2).merge("title"=>"العلم"))
    index("العلم", id: 2)
    assert_equal 3, bodies("علم").size
    assert_empty bodies("علم", "tab"=>"media")
    assert_equal [2], search("الع", "tab"=>"media").results(0).map { it["id"] }
    frame = @view.render("/media/1/transcript_segments", {"q"=>"علم", "language"=>"ar"})
    assert_includes frame, "فضل <mark>العلم</mark> &lt;b&gt; &amp; {{name}}"
    assert_equal 1, frame.scan("<mark>").size
    refute_includes frame, "الدرس"
    assert_includes @view.render("/media/1/transcript_segments", {}), "الدرس"
  end

  def test_first_page_ranks_ids_before_loading_text_and_keeps_ties_across_pages
    index(*Array.new(15, "طلب العِلْم"), "العِلْم")
    expected = search("علم").results(0)
    first = search("علم")
    first.define_singleton_method(:matching) { raise "unexpected full join" }
    rows = first.results(0, limit: 11)
    assert_equal expected.take(11), rows
    assert_equal 75, rows.first["start"]
    assert_equal "طلب <mark>العِلْم</mark>", @view.highlight_passage(rows.last)
    assert_equal expected, rows.take(10) + search("علم").results(10, limit: 11)
  end

  def test_unsaved_top_matches_cannot_displace_saved_results_or_hide_the_next_page
    index(*Array.new(11, "العلم"))
    save(media(2))
    index(*Array.new(11, "العلم"), id: 2)
    @library.run("UPDATE media SET saved_at=NULL WHERE id=1")
    rows = search("علم").results(0, limit: 11)
    assert_equal Array.new(11, 2), rows.map { it["media_id"] }
    assert_equal search("علم").results(0), rows
    assert_includes @view.render("/search/results", {"q"=>"علم"}), 'loading="lazy"'
  end

  def test_missing_passage_in_the_index_cannot_hide_the_next_page
    index(*Array.new(12, "العلم"))
    # A stale FTS entry wins the tie but has no text to highlight.
    @library.run("INSERT INTO arabic_search(rowid,terms) VALUES(0,?)", "العلم")
    expected = search("علم").results(0)
    assert_equal 12, expected.size
    assert_equal expected.take(11), search("علم").results(0, limit: 11)
    assert_includes @view.render("/search/results", {"q"=>"علم"}), 'loading="lazy"'
  end

  def test_pagination_filters_and_sort_use_the_same_match
    rows = (2..4).map do |id|
      row = media(id).merge("duration"=>60 * id, "published_at"=>"202#{id}-01-01", "position"=>id,
        "speakers"=>[{"id"=>id,"name"=>"Speaker #{id}"}], "channels"=>[{"id"=>id,"name"=>"Channel #{id}"}])
      save(row)
      index(*(id == 2 ? Array.new(25, "طلب علم") : ["طلب العلم"]), id:)
      row
    end
    @library.store_playlist({"id"=>8, "title"=>"درس", "media"=>rows.drop(1)}, confirm: true)
    @library.run("UPDATE media SET saved_at=NULL WHERE id=4")
    all = search("طلب علم", "sort"=>"newest")
    ids = all.results(0).map { it["id"] }
    assert_equal 26, ids.uniq.length
    assert_equal 3, all.results(0, limit: 1).first["media_id"]
    assert_equal ids, [0, 10, 20].flat_map { |n| all.results(n, limit: 11).take(10).map { it["id"] } }
    assert_equal 5, bodies("طلب علم", "through"=>"5").size
    assert_equal 5, search("طلب علم", "through"=>"5").results(0, limit: 11).size
    assert_equal [3], search("العلم", "_standard"=>"1").results(0, limit: 11).map { it["media_id"] }
    {"speaker_ids[]" => "3", "channel_ids[]" => "3", "playlist_ids[]" => "8",
     "duration_min" => "180", "published_from" => "2023-01-01"}.each do |key, value|
      assert_equal [3], search("علم", key => value).results(0, limit: 11).map { it["media_id"] }
    end
    scoped = search("علم", "speaker_ids[]" => "3")
    assert_equal [2, 3], scoped.choices("speakers").map { it["id"] }
    assert_equal [3], scoped.choices("channels").map { it["id"] }
    assert_equal [2], search("علم", "_standard"=>"1").choices("speakers").map { it["id"] }
    assert_equal [8], scoped.choices("playlists").map { it["id"] }
    assert_empty bodies("علم", "speaker_ids[]" => "3", "duration_max" => "179")
  end

  def test_missing_extension_and_older_build_writes_do_not_leave_stale_matches
    index("العلم")
    before = @library.search("علم").first["id"]
    reopen(StandardLibrary)
    assert_empty bodies("علم")
    assert_equal ["العلم"], bodies("العلم")
    index("الكتاب")
    assert_equal before, @library.search("الكتاب").first["id"]
    reopen(readonly: true)
    refute @library.arabic_index?
    assert_empty bodies("علم")
    assert_equal ["الكتاب"], bodies("الكتاب")
    reopen
    assert_equal ["الكتاب"], bodies("كتاب")
    assert_empty bodies("علم")
    verify_indexes
    reopen(readonly: true)
    assert_equal ["الكتاب"], bodies("كتاب")
  end

  def test_a_lazy_page_started_before_upgrade_keeps_its_original_result_set
    reopen(StandardLibrary)
    index(*Array.new(15, "طلب علم"), *Array.new(Faqieh::ArabicIndex::BATCH, "العلم"))
    reopen
    view = Faqieh::View.new(@library, @profile, false)
    page = view.render("/search/results", {"q"=>"علم"})
    assert_includes page, "data-standard-search"
    lazy = URI(CGI.unescapeHTML(page[%r{src="(/_desktop/search/results[^"]+)"},1]))
    assert @library.backfill_arabic_index
    assert @library.arabic_index?
    second = view.render("/search/results", URI.decode_www_form(lazy.query).to_h)
    assert_equal 5, second.scan('data-search-result-kind="transcript"').size
    assert_equal 50, bodies("علم").size
    refute_includes view.render("/search/results", {"q"=>"علم"}), "data-standard-search"
  end

  def test_resume_a_partial_migration_with_deletions_and_reused_ids
    reopen(StandardLibrary)
    count = Faqieh::ArabicIndex::BATCH * 2 + 3
    index(*Array.new(count, "العلم"))
    reopen
    refute @library.arabic_index?
    assert_equal count, search("العلم").results(0, limit: count).size
    assert_empty bodies("علم")
    reopen(readonly: true)
    refute @library.arabic_index?
    refute @library.backfill_arabic_index
    reopen
    refute @library.arabic_index?
    @library.run("DELETE FROM media WHERE id=1")
    save(media(2))
    index("اللغة", id: 2)
    assert @library.backfill_arabic_index
    assert @library.arabic_index?
    assert_empty bodies("علم")
    assert_equal ["اللغة"], bodies("لغة")
    verify_indexes
  end

  def test_version_refresh_rollback_cascade_and_recovery
    index("العلم")
    @library.run("UPDATE arabic_index SET version='older'")
    reopen(readonly: true)
    refute @library.arabic_index?
    reopen
    assert_equal ["العلم"], bodies("علم")
    assert_equal Tokenizer::REVISION, @library.first("SELECT version FROM arabic_index")["version"]
    assert_raises(RuntimeError) do
      @library.transaction { @library.run("DELETE FROM media WHERE id=1"); raise "interrupted" }
    end
    assert_equal ["العلم"], bodies("علم")
    uuid = @library.get("uuid")
    @library.close
    Faqieh::Recovery.restore(@profile.library_path, uuid)
    reopen
    assert_empty bodies("علم")
    assert @library.rebuild_batch
    assert_equal ["العلم"], bodies("علم")
    @library.run("DELETE FROM media WHERE id=1")
    assert_empty bodies("علم")
    verify_indexes
  end

  def test_full_drive_during_migration_keeps_previous_search_usable
    limited = Class.new(Faqieh::Library) do
      def prepare_arabic_index(...)
        run("PRAGMA max_page_count=#{first('PRAGMA page_count').values.first}")
        super
      end
    end
    index("الكتاب")
    @library.run("DROP TABLE arabic_search")
    @library.run("VACUUM")
    _, warnings = capture_io { reopen(limited) }
    assert_includes warnings, "Not enough space"
    refute @library.arabic_index?
    assert_equal ["الكتاب"], bodies("الكتاب")
    reopen
    assert_equal ["الكتاب"], bodies("كتاب")
    verify_indexes
  end

  def test_quota_during_backfill_keeps_the_library_open_and_retries_the_batch
    limited = Class.new(Faqieh::Library) do
      def backfill_arabic_index
        return super if @failed
        @failed = true
        raise SQLite3::IOException
      end

      private def probe_write = raise(Errno::ENOSPC)
    end
    index("الكتاب")
    @library.run("UPDATE arabic_index SET version='older'")
    _, warnings = capture_io { reopen(limited) }
    assert_includes warnings, "Not enough space"
    assert @library.mounted?
    refute @library.arabic_index?
    assert_equal ["الكتاب"], bodies("الكتاب")
    assert @library.backfill_arabic_index
    assert_equal ["الكتاب"], bodies("كتاب")
    verify_indexes
  end

  def test_unrelated_io_error_at_open_is_not_treated_as_a_quota
    broken = Class.new(Faqieh::Library) do
      def backfill_arabic_index = raise(SQLite3::IOException)
      private def probe_write = raise(Errno::EIO)
    end
    assert_raises(SQLite3::IOException) { reopen(broken) }
  end

  def test_extension_loading_is_disabled_after_open
    assert @library.arabic_index?
    assert_equal 0, @library.first("PRAGMA trusted_schema").values.first
    error = assert_raises(SQLite3::SQLException) { @library.run("SELECT load_extension(?)", Faqieh::ArabicIndex::EXTENSION) }
    assert_match(/not authorized/, error.message)
  end
end
