require_relative "test_helper"

class FeedTest < DesktopTest
  def setup
    super
    save(media(1).merge("checkpoint" => 1))
    @library.set("checked_at", 1)
    @requests = []
    @pages = {"changes" => {"version" => 1, "latest" => 2, "earliest" => 1, "editions" => [1,2]},
              "changes/2" => {"id" => 2, "changes" => [["media", 1, "revision"],["media", 42, "other"]]}}
    @record = media(1).merge("title" => "Changed", "speakers" => [{"id" => 10, "name" => "New"}])
    @worker = Faqieh::Downloads.new(@library, self, active: -> { true })
    @feed = @worker.feed
  end

  def json(path)
    @requests << path
    @pages.fetch(path.delete_prefix("/desktop/v1/"))
  end

  def manifest(kind, id, refresh:)
    @requests << [kind, id]
    raise @throttled if @throttled
    raise Faqieh::Catalog::Failure unless @record
    @record.merge("id" => id)
  end

  def segments(_, lang) = [segment(56, lang == "ar" ? "أَحْمَد" : "Knowledge")]

  def test_daily_changes_stay_pending_while_reading
    @feed.reading = 1
    @feed.tick(86_400)
    assert_empty @requests
    @feed.tick(86_401)
    assert_equal %w[/desktop/v1/changes /desktop/v1/changes/2], @requests
    assert_empty @library.search("احمد")
    @feed.reading = nil
    @feed.tick(86_402)
    assert_equal ["media",1], @requests.last
    assert_equal 3, @requests.size
    assert_equal "Changed", @library.collection("speakers", 10).first["title"]
    assert_equal 56, @library.search("احمد").first["start"]
    assert_equal "en", @library.search("Knowledge").first["language"]
    @feed.request
    @feed.tick(86_403)
    assert_equal "/desktop/v1/changes", @requests.last
    assert_equal 4, @requests.size
  end

  def test_manual_checks_apply_current_changes_once_before_the_next_daily_edition
    @pages["changes"].merge!("latest" => 1, "editions" => [1], "current" => [["media",1,"current-1"]])
    2.times do
      @feed.request
      @feed.tick(20)
    end
    assert_equal [["media",1]], @requests.grep(Array)
    assert_equal 56, @library.search("احمد").first["start"]
    assert_equal 1, @library.get("checkpoint").to_i
  end

  def test_pending_retries_survive_reopen_without_treating_a_missing_response_as_exclusion
    record = @record
    @record = nil
    @feed.tick(86_401)
    assert_equal 0, @library.saved(1)["excluded"]
    @record = record
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    Faqieh::Downloads.new(@library, self, active: -> { true }).feed.tick(86_702)
    assert_equal "Changed", @library.saved(1)["title"]
    assert_equal 1, @requests.count("/desktop/v1/changes")
  end

  def test_unmodified_snapshot_entries_do_not_fetch_details
    save(media(2).merge("revision" => "saved"))
    @pages["changes"]["earliest"] = 2
    @pages["changes/snapshot?checkpoint=2&after=0"] = {"checkpoint"=>2, "changes"=>[["media",2,"saved"]]}
    @feed.tick(86_401)
    assert_equal %w[/desktop/v1/changes /desktop/v1/changes/snapshot?checkpoint=2&after=0], @requests
  end

  def test_only_background_lookups_request_the_refresh_quota
    catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    paths = []
    record = @record
    catalog.define_singleton_method(:json) do |path|
      paths << path
      record
    end
    @library.run("INSERT INTO changes(kind,resource_id,revision) VALUES ('media',1,'r1')")
    Faqieh::Feed.new(@library, catalog, active: -> { true }) { }.tick(10)
    catalog.stream_source(1)
    catalog.manifest("playlist", 1)
    assert_equal %w[/desktop/v1/media/1?refresh=1 /desktop/v1/media/1 /desktop/v1/playlists/1], paths
  end

  def test_repeated_wakes_and_manual_checks_share_the_refresh_limit
    save(media(2))
    (3..11).each { save(media(it)) }
    (2..10).each { @pages["changes/2"]["changes"] << ["media", it, "revision"] }
    @pages["changes/2"]["changes"] << ["media", 11, "excluded"]
    @feed.tick(86_401)
    assert_equal 1, @requests.grep(Array).size
    assert_equal 1, @library.saved(11)["excluded"]
    @feed.request
    @feed.tick(86_401.9)
    assert_equal 1, @requests.grep(Array).size
    @feed.tick(86_402)
    assert_equal 2, @requests.grep(Array).size
    assert_equal "pending", @feed.status
  end

  def test_throttled_manifest_pauses_all_refreshes_across_restart_and_manual_retry
    save(media(2))
    @pages["changes/2"]["changes"] << ["media", 2, "revision"]
    @throttled = Faqieh::Catalog::Throttled.new("90")
    resume_at = @throttled.retry_at.ceil
    @feed.tick(Time.now.to_i)
    assert_equal 1, @requests.grep(Array).size
    @throttled = nil
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    feed = Faqieh::Downloads.new(@library, self, active: -> { true }).feed
    feed.request
    feed.tick(resume_at - 1)
    assert_equal 1, @requests.grep(Array).size
    feed.tick(resume_at)
    feed.tick(resume_at + 1)
    assert_equal "idle", feed.status
    assert_equal "Changed", @library.saved(1)["title"]
    assert_equal "Changed", @library.saved(2)["title"]
  end

  def test_throttled_correction_waits_for_the_shared_transcript_quota
    now = Time.now.to_i
    limit = Faqieh::Catalog::Throttled.new("60")
    define_singleton_method(:segments) { |*| raise limit }
    @feed.tick(now)
    @feed.tick(now + 59)
    assert_equal 1, @requests.count(["media", 1])
    assert_equal "pending", @feed.status
    @feed.tick(limit.retry_at.ceil)
    assert_equal 2, @requests.count(["media", 1])
  end

  def test_failed_correction_and_reading_during_a_fetch_defer_the_update
    library = @library
    library.index(1,"ar",[segment(56, "قديم")],"before")
    failing = true
    opening = true
    define_singleton_method(:segments) do |id, _|
      raise Faqieh::Catalog::Failure if failing
      @feed.reading = id if opening
      [segment(56, "جديد")]
    end
    @feed.tick(86_401)
    assert_equal 1, library.search("قديم").size
    failing = false
    @feed.request
    @feed.tick(86_402)
    assert_equal 1, library.search("قديم").size
    opening = false
    @feed.reading = nil
    @feed.tick(86_403)
    assert_empty library.search("قديم")
    assert_equal 2, library.search("جديد").size
  end

  def test_stale_catalog_keeps_other_media_and_marks_explicit_exclusions
    save(media(2))
    @library.store_playlist({"id"=>3,"title"=>"List","media"=>[media(2).merge("position"=>7)]}, confirm: true)
    @pages["changes"]["earliest"] = 2
    @pages["changes/snapshot?checkpoint=2&after=0"] = {"checkpoint"=>2,"changes"=>[["playlist",3,"excluded"]], "after"=>50}
    @pages["changes/snapshot?checkpoint=2&after=50"] = {"checkpoint"=>2,"changes"=>[["media",1,"excluded"]]}
    @feed.tick(86_401)
    assert_equal 1, @library.playlist(3)["excluded"]
    assert_equal 1, @library.saved(1)["excluded"]
    assert_equal 0, @library.saved(2)["excluded"]
    assert_equal 7, @library.collection("playlists",3).first["position"]
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
    assert_equal 3, @requests.size
  end
end
