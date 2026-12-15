require_relative "test_helper"
require_relative "search_trial/comparison"
require_relative "search_trial/score"

class SearchTrialTest < DesktopTest
  def setup
    super
    save(media(1))
    @library.index(1, "ar", [segment(10, "علم"), segment(20, "العلم"), segment(30, "ولا يجوز")], "1")
  end

  def compare(*queries)
    SearchTrial::Comparison.run(@library.directory, queries)
  end

  def score(report, sheet) = SearchTrial::Score.new(report, sheet).report

  def test_snapshot_is_read_only_and_only_review_text_is_in_the_blind_sheet
    file = File.join(@library.directory, "library.sqlite3")
    before = Digest::SHA256.file(file).hexdigest
    report, sheet = compare({"q"=>"علم", "params"=>{"duration_min"=>"60"}, "sensitive"=>false})
    assert_equal before, report["library_sha256"]
    assert_equal before, Digest::SHA256.file(file).hexdigest
    assert report["source_sha256"].key?("lib/faqieh/search.rb")
    assert report["source_sha256"].key?("test/search_trial/forms.rb")
    query = report["queries"].first
    assert_equal "60", query.dig("params", "duration_min")
    assert_equal query["a"] + query["added"], query["b"]
    assert_equal 2, sheet.size
    sheet.each do |row|
      assert_equal %w[body id q relevant], row.keys.sort
      assert_nil row["relevant"]
      hit = query["passages"].fetch(row["id"])
      assert_equal 1, hit["media_id"]
      assert_equal Digest::SHA256.hexdigest(row["body"]), hit["body_sha256"]
      assert_equal "<mark>#{row["body"]}</mark>", hit["b_html"]
    end
    assert_equal 20, query.dig("passages", query["added"].first, "start")
  end

  def test_pool_includes_additions_beyond_top_twenty_but_no_uninspected_tail
    segments = Array.new(15) { segment(it, "علم") } + Array.new(25) { segment(it + 15, "العلم") }
    @library.index(1, "ar", segments, "2")
    report, sheet = compare({"q"=>"علم", "sensitive"=>false})
    query = report["queries"].first
    assert_equal [15, 20, 20, 35], [query["a"].size, query["b"].size, query["added"].size, sheet.size]
    sheet.each { it["relevant"] = true }
    result = score(report, sheet)
    assert_equal "inconclusive", result["verdict"]
    assert_equal 1.0, result["mean_added_precision"]
    assert_in_delta 0.05, result["lower_95"]
    assert_in_delta 15.0 / 35, result["sparse_recall_at_20"]["a"]
    assert_in_delta 20.0 / 35, result["sparse_recall_at_20"]["b"]
  end

  def test_invalid_queries_and_partial_snapshots_are_rejected
    assert_raises(KeyError) { compare({"q"=>"علم"}) }
    assert_raises(ArgumentError) { compare({"q"=>"ـ", "sensitive"=>false}) }
    assert_raises(ArgumentError) { compare({"q"=>"علم " * 13, "sensitive"=>false}) }
    assert_raises(ArgumentError) { compare({"q"=>"علم", "sensitive"=>false, "params"=>{"tab"=>"media"}}) }
    @library.run("INSERT INTO rebuild VALUES (1, 'ar')")
    assert_raises(ArgumentError) { compare({"q"=>"علم", "sensitive"=>false}) }
  end

  def test_incomplete_duplicate_changed_and_foreign_judgments_are_rejected
    report, sheet = compare({"q"=>"علم", "sensitive"=>false})
    assert_raises(ArgumentError) { score(report, sheet) }
    sheet.each { it["relevant"] = true }
    assert_raises(ArgumentError) { score(report, sheet.take(1)) }
    assert_raises(ArgumentError) { score(report, sheet + sheet.take(1)) }
    assert_raises(ArgumentError) { score(report, sheet.map { it.merge("id"=>SecureRandom.hex) }) }
    assert_raises(ArgumentError) { score(report, sheet.map { it.merge("body"=>"new") }) }
    assert_raises(ArgumentError) { score(report, sheet.map { it.merge("q"=>"new") }) }
  end

  def test_sensitive_errors_fail_even_when_aggregate_would_be_inconclusive
    report, sheet = compare({"q"=>"لا يجوز", "sensitive"=>false}, {"q"=>"القرية", "sensitive"=>false})
    assert report["queries"].first["sensitive"]
    sheet.each { it["relevant"] = false }
    result = score(report, sheet)
    assert_equal "failed_sensitive", result["verdict"]
    assert_equal 1, result["new_sensitive_errors"]
    assert_equal 2, result["sparse_without_relevant"]
    assert_nil result["sparse_recall_at_20"]["b"]
    sheet.each { it["relevant"] = true }
    result = score(report, sheet)
    assert_equal 1, result["recovered_zero_hit_queries"]
    assert_equal [[nil, 1], [nil, nil]], result["first_relevant_rank"]
    assert_in_delta 0.05, result["precision_at_10"]["b"]
  end

  def test_numeric_criteria_use_whole_queries_and_the_all_perfect_bound
    # Artificial score inputs exercise the arithmetic only.
    queries = 60.times.map { |i| {"q"=>"بحث#{i}", "a"=>[], "b"=>[], "added"=>[], "passages"=>{}} }
    sheet = []
    queries.take(30).each_with_index do |query, i|
      (i.zero? ? 10 : 1).times do |j|
        id = "#{i}-#{j}"
        query["b"] << id
        query["added"] << id
        query["passages"][id] = {"body_sha256"=>Digest::SHA256.hexdigest(id)}
        sheet << {"id"=>id, "q"=>query["q"], "body"=>id, "relevant"=>true}
      end
    end
    report = {"queries"=>queries}
    result = score(report, sheet)
    assert_equal "passed_numeric_checks", result["verdict"]
    assert_in_delta 0.05**(1.0 / 30), result["lower_95"]
    sheet.take(10).each { it["relevant"] = false }
    result = score(report, sheet)
    assert_in_delta 29.0 / 30, result["mean_added_precision"]
    assert_in_delta 27.0 / 30, result["lower_95"]
    queries.last["q"] = queries.first["q"]
    assert_equal "inconclusive", score(report, sheet)["verdict"]
  end
end
