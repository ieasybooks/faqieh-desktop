require_relative "test_helper"

class FeedTest < DesktopTest
  def setup
    super
    save(media(1).merge("checkpoint" => 1))
    @library.set("checked_at", 1)
    @requests = []
    @pages = {"1" => page([["media", 1, "revision"], ["media", 42, "other"]]), "2" => page([])}
    @record = media(1).merge("title" => "Changed", "speakers" => [{"id" => 10, "name" => "New"}])
    @worker = Faqieh::Downloads.new(@library, self, active: -> { true })
    @feed = @worker.feed
  end

  def page(rows, checkpoint: 2, mode: "incremental", cursor: nil)
    changes = rows.map { |type, id, revision| {"type" => type, "id" => id, "revision" => revision} }
    {"data" => {"checkpoint" => checkpoint, "mode" => mode, "changes" => changes, "next_cursor" => cursor}}
  end

  def json(path)
    @requests << path
    @pages.fetch(path.delete_prefix("/api/v1/catalog/changes?since="))
  end

  def manifest(kind, id, refresh:)
    @requests << [kind, id]
    raise @throttled if @throttled
    raise Faqieh::Catalog::Failure unless @record
    @record.merge("id" => id)
  end

  def segments(_, lang, **) = [segment(56, lang == "ar" ? "أَحْمَد" : "Knowledge")]

  def picture(source)
    @pictures ||= []
    @pictures << source
    raise Faqieh::Catalog::Failure if @fail_picture
    ["webp-body", "image/webp"]
  end

  def test_a_failed_picture_is_retried_once_per_check_without_a_revision_change
    @record["image"] = "cover"
    @fail_picture = true
    @feed.tick(86_401)
    @feed.tick(86_710)
    assert_equal ["cover"], @pictures
    assert_equal "idle", @feed.status
    assert_equal "Changed", @library.saved(1)["title"]
    @fail_picture = false
    @feed.request
    @feed.tick(86_711)
    assert @library.picture("media", 1, "cover")
    @feed.tick(173_111)
    assert_equal ["cover", "cover"], @pictures
    assert_equal 2, @requests.count(["media", 1])
  end

  def test_artwork_quota_errors_reach_the_download_space_pause
    skip "No quota errno on this system" unless defined?(Errno::EDQUOT)
    @record["image"] = "cover"
    define_singleton_method(:picture) { |_| raise Errno::EDQUOT }
    assert_raises(Errno::EDQUOT) { @feed.tick(86_401) }
    assert_equal "checking", @feed.status
    assert_equal 0, @library.first("SELECT retry_at FROM changes WHERE resource_id=1")["retry_at"]
  end

  def test_a_truncated_picture_is_not_cached_and_retries_without_a_revision_change
    image = @record["image"] = "https://files.faqieh.com/cover.webp"
    catalog = Faqieh::Catalog.new("https://faqieh.test", offline: -> { false })
    bodies = ["abc", "abcdef"]
    catalog.define_singleton_method(:request) do |*, &receive|
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response["Content-Type"] = "image/webp"
      response["Content-Length"] = "6"
      response.define_singleton_method(:read_body) { |&read| read.call(bodies.shift) }
      receive.call(response)
    end
    define_singleton_method(:picture) { |source| catalog.picture(source) }

    @feed.tick(86_401)
    refute @library.picture("media", 1, image)
    @feed.request
    @feed.tick(86_402)
    assert_equal Digest::SHA256.hexdigest("abcdef"), @library.picture("media", 1, image)
    assert_empty bodies
  end

  def test_a_download_waiting_for_a_portrait_retries_after_restart_even_without_a_revision
    save(media(3).merge("channels" => [{"id" => 8, "name" => "Channel", "image_pending" => true}]))
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    feed = Faqieh::Downloads.new(@library, self, active: -> { true }).feed
    @pages["1"] = page([])
    @record["channels"] = [{"id" => 8, "name" => "Channel", "image" => "portrait"}]
    feed.tick(86_401)
    assert @library.picture("media", 3, "portrait")
    assert_equal [["media", 3]], @requests.grep(Array)
    feed.tick(172_801)
    assert_equal [["media", 3]], @requests.grep(Array)
  end

  def test_a_pending_playlist_cover_is_refreshed_and_removal_cancels_any_further_retry
    @pages["1"] = page([])
    @record = {"id" => 8, "title" => "List", "media" => [], "revision" => "same", "image_pending" => true}
    @library.store_playlist(@record, confirm: true)
    @feed.tick(86_401)
    assert_equal "idle", @feed.status
    @record.delete("image_pending")
    @record["image"] = "cover"
    @feed.tick(172_801)
    assert @library.picture("playlist", 8, "cover")
    assert_equal "cover", @library.playlist(8)["image"]
    assert_equal 2, @requests.count(["playlist", 8])
    @library.store_playlist(@record, confirm: true)
    @library.remove([], 8)
    @feed.tick(259_201)
    assert_equal 2, @requests.count(["playlist", 8])
  end

  def test_daily_changes_stay_pending_while_reading
    @feed.reading = 1
    @feed.tick(86_400)
    assert_empty @requests
    @feed.tick(86_401)
    assert_equal %w[/api/v1/catalog/changes?since=1], @requests
    assert_empty @library.search("احمد")
    @feed.reading = nil
    @feed.tick(86_402)
    assert_equal ["media",1], @requests.last
    assert_equal 2, @requests.size
    assert_equal "Changed", @library.collection("speakers", 10).first["title"]
    assert_equal 56, @library.search("احمد").first["start"]
    assert_equal "en", @library.search("Knowledge").first["language"]
    @feed.request
    @feed.tick(86_403)
    assert_equal "/api/v1/catalog/changes?since=2", @requests.last
    assert_equal 3, @requests.size
  end

  def test_manual_checks_apply_current_changes_once_before_the_next_daily_edition
    @pages["1"] = page([["media",1,"current-1"]], checkpoint: 1)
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
    assert_equal 1, @requests.count("/api/v1/catalog/changes?since=1")
  end

  def test_a_missing_manifest_waits_for_the_next_daily_check_and_keeps_saved_text
    @library.index(1, "en", [segment(2, "original")], "v1")
    @throttled = Faqieh::Catalog::NotFound.new
    @feed.tick(86_401)
    @feed.tick(86_702)
    assert_equal 1, @requests.count(["media", 1])
    assert_equal 0, @library.saved(1)["excluded"]
    assert_equal 1, @library.search("original").size
    @throttled = nil
    @feed.tick(172_801)
    assert_equal 2, @requests.count(["media", 1])
    assert_equal "idle", @feed.status
  end

  def test_transcript_withdrawal_survives_catalog_restoration
    @library.index(1, "ar", [segment(2, "الكتاب")], "a1")
    @library.index(1, "en", [segment(2, "original")], "e1")
    @record["transcripts"].delete("ar")
    @feed.tick(86_401)
    assert_empty @library.search("الكتاب")
    assert_empty @library.run("SELECT * FROM search WHERE search MATCH 'الكتاب'")
    refute File.exist?(@library.transcript(1, "ar"))
    uuid = @library.get("uuid")
    @library.close
    Faqieh::Recovery.restore(@profile.library_path, uuid)
    @library = Faqieh::Library.new(@profile.library_path)
    @library.rebuild_batch
    assert_empty @library.search("الكتاب")
    assert_equal 1, @library.search("original").size
  end

  def test_a_replacement_recording_cannot_retime_the_local_copy
    @library.index(1, "en", [segment(2, "original")], "e0")
    @record["audio"]["checksum"] = Digest::MD5.base64digest("replaced")
    @record["duration"] = 500
    @feed.tick(86_401)
    assert_equal "idle", @feed.status
    row = @library.saved(1)
    assert_equal "Changed", row["title"]
    assert_equal 165, JSON.parse(row["metadata"])["duration"]
    assert_equal "abcdefgh", File.read(@library.audio(row))
    assert_equal [2], @library.search("original").map { it["start"] }
    assert_empty @library.search("Knowledge")
    @worker.control("retry_text", 1)
    @worker.transcripts(JSON.parse(@worker.next_job["metadata"]))
    assert_equal [2], @library.search("original").map { it["start"] }
  end

  def test_unmodified_snapshot_entries_do_not_fetch_details
    save(media(2).merge("revision" => "saved"))
    @pages["1"] = page([["media",2,"saved"]], mode: "snapshot")
    @feed.tick(86_401)
    assert_equal %w[/api/v1/catalog/changes?since=1], @requests
  end

  def test_only_a_complete_snapshot_can_replace_a_checkpoint_ahead_of_the_server
    @library.set("checkpoint", 87)
    @pages["87"] = page([["media", 1, "excluded"]], checkpoint: 5)
    @feed.tick(86_401)
    assert_equal "error", @feed.status
    assert_equal 87, @library.get("checkpoint").to_i
    assert_equal 0, @library.saved(1)["excluded"]

    @pages["87"] = page([["media", 1, "excluded"]], checkpoint: 5, mode: "snapshot")
    @feed.tick(86_702)
    assert_equal "idle", @feed.status
    assert_equal 5, @library.get("checkpoint").to_i
    assert_equal 1, @library.saved(1)["excluded"]
  end

  def test_incomplete_snapshot_is_replayed_before_advancing_or_applying_changes
    @pages["1"] = page([["media",1,"excluded"]], mode: "snapshot", cursor: "opaque/value")
    @feed.tick(86_401)
    assert_equal "error", @feed.status
    assert_equal 1, @library.get("checkpoint").to_i
    assert_equal 0, @library.saved(1)["excluded"]
    @pages["1&cursor=opaque%2Fvalue"] = page([], mode: "snapshot")
    @feed.tick(86_702)
    assert_equal 2, @library.get("checkpoint").to_i
    assert_equal 1, @library.saved(1)["excluded"]
  end

  def test_an_interrupted_manual_sync_cannot_apply_an_exclusion_after_restart
    @pages["1"] = page([["media", 1, "excluded"]], mode: "snapshot", cursor: "missing")
    @feed.request
    @feed.tick(2)
    assert_equal "error", @feed.status
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    Faqieh::Downloads.new(@library, self, active: -> { true }).feed.tick(3)
    assert_equal 0, @library.saved(1)["excluded"]
    assert_equal 1, @library.get("checkpoint").to_i
  end

  def test_a_library_without_a_checkpoint_starts_from_zero_before_new_downloads
    @library.run("DELETE FROM settings WHERE key='checkpoint'")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    save(media(2).merge("checkpoint" => 20))
    @pages["0"] = page([["media", 1, "excluded"]], mode: "snapshot")
    Faqieh::Downloads.new(@library, self, active: -> { true }).feed.tick(86_401)
    assert_equal 1, @library.saved(1)["excluded"]
    assert_equal 0, @library.saved(2)["excluded"]
  end

  def test_feed_retry_after_survives_manual_clicks_and_reopen
    limited = Faqieh::Catalog::Throttled.new("999999999")
    assert_in_delta Time.now.to_f + 3600, limited.retry_at, 1
    first = true
    requests = []
    define_singleton_method(:json) do |path|
      requests << path
      raise limited if first
      page([])
    end
    @feed.tick(Time.now.to_i)
    assert_equal "error", @feed.status
    first = false
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    feed = Faqieh::Downloads.new(@library, self, active: -> { true }).feed
    feed.request
    feed.tick(limited.retry_at - 1)
    assert_equal 1, requests.size
    feed.tick(limited.retry_at + 1)
    assert_equal 2, requests.size
    assert_equal 2, @library.get("checkpoint").to_i
  end

  def test_media_removed_between_pages_stays_removed
    requests = []
    define_singleton_method(:json) do |path|
      requests << path
      if requests.one?
        page([["media", 1, "changed"]], cursor: "next")
      else
        @library.remove([1])
        page([])
      end
    end
    @feed.tick(86_401)
    assert_equal 2, requests.size
    assert_empty @requests.grep(Array)
    assert_nil @library.item(1)
    assert_equal "idle", @feed.status
  end

  def test_latest_revision_wins_without_reapplying_an_acknowledged_change
    @pages["1"] = page([["media", 1, "current"]], checkpoint: 1)
    @feed.request
    @feed.tick(10)
    @pages["1"] = page([["media", 1, "daily"], ["media", 1, "current"]])
    @feed.request
    @feed.tick(20)
    assert_equal [["media", 1]], @requests.grep(Array)
    assert_equal 2, @library.get("checkpoint").to_i
  end

  def test_malformed_pages_cannot_advance_a_checkpoint
    [page([], cursor: false), page([], mode: "unsupported"), page([], mode: "snapshot", checkpoint: -1), page([["media", 1, nil]]),
     { "data" => page([])["data"].merge("changes" => [["media", 1, "excluded"]]) }].each do |bad|
      @pages["1"] = bad
      @feed.request
      @feed.tick(86_401)
      assert_equal "error", @feed.status
      assert_equal 1, @library.get("checkpoint").to_i
    end
  end

  def test_repeated_cursors_or_mixed_checkpoints_cannot_complete_a_sync
    @pages["1"] = page([], cursor: "next")
    @pages["1&cursor=next"] = page([], cursor: "next")
    @feed.tick(86_401)
    assert_equal "error", @feed.status
    @pages["1&cursor=next"] = page([], checkpoint: 3)
    @feed.tick(86_702)
    assert_equal "error", @feed.status
    assert_equal 1, @library.get("checkpoint").to_i
  end

  def test_only_changed_languages_are_downloaded
    @library.index(1,"ar",[segment(5, "درس")],"a1")
    @library.index(1,"en",[segment(5, "Old")],"old")
    languages = []
    define_singleton_method(:segments) { |_, lang, **| languages << lang; [segment(5, "New")] }
    @feed.tick(86_401)
    assert_equal ["en"], languages
    assert_equal 1, @library.search("درس").size
    assert_equal 1, @library.search("New").size
    assert_empty @library.search("Old")
  end

  def test_repeated_wakes_and_manual_checks_share_the_refresh_limit
    save(media(2))
    (3..11).each { save(media(it)) }
    @pages["1"] = page((1..10).map { ["media", it, "revision"] } + [["media", 11, "excluded"]])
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
    @pages["1"] = page([["media", 1, "revision"], ["media", 2, "revision"]])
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
    view = Faqieh::View.new(@library, @profile, false)
    queue = view.render("/queue", {})
    assert_match(/data-idle[^>]+hidden/, queue)
    refute_match(/data-queue-updates[^>]+hidden/, queue)
    assert_equal "pending", Faqieh::Downloads.new(@library, self, active: -> { false }).feed.status
    @feed.tick(limit.retry_at.ceil)
    assert_equal 2, @requests.count(["media", 1])
  end

  def test_failed_correction_and_reading_during_a_fetch_defer_the_update
    library = @library
    library.index(1,"ar",[segment(56, "قديم")],"before")
    failing = true
    opening = true
    define_singleton_method(:segments) do |id, _, **|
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
    @pages["1"] = page([["playlist",3,"excluded"]], mode: "snapshot", cursor: "next")
    @pages["1&cursor=next"] = page([["media",1,"excluded"]], mode: "snapshot")
    @feed.tick(86_401)
    assert_equal 1, @library.playlist(3)["excluded"]
    assert_equal 1, @library.saved(1)["excluded"]
    assert_equal 0, @library.saved(2)["excluded"]
    assert_equal 7, @library.collection("playlists",3).first["position"]
    assert_equal "abcdefgh", File.read(@library.audio(@library.saved(1)))
    assert_equal 2, @requests.size
  end
end
