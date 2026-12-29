require_relative "test_helper"

class CatalogTest < DesktopTest
  def setup
    super
    @requests = requests = []
    @responses = responses = []
    @catalog = Faqieh::Catalog.new("https://faqieh.com", offline: -> { false })
    @catalog.define_singleton_method(:json) do |path|
      uri = URI(path)
      requests << [uri.path, URI.decode_www_form(uri.query).to_h]
      response = responses.shift
      raise response if response.is_a?(Exception)
      response || raise("Unexpected request #{path}")
    end
  end

  def detail(data, checkpoint: 7)
    {"meta" => {"checkpoint" => checkpoint}, "data" => data}
  end

  def member(id, position = id)
    {"id" => id, "title" => "Title #{id}", "revision" => "r#{id}", "playlist_position" => position,
     "download" => {"content_type" => "audio/webm; codecs=opus", "bytes" => 8, "checksum" => Digest::MD5.base64digest("abcdefgh")}}
  end

  def page(rows, version: "v1", number: 1, total: rows.size, following: nil)
    {"meta" => {"checkpoint" => 9, "playlist_version" => version}, "data" => rows,
     "pagination" => {"current_page" => number, "total_count" => total, "next_page" => following}}
  end

  def playlist
    detail({"id" => 1, "title" => "List", "revision" => "daily", "thumbnail_urls" => {"card" => "cover"}})
  end

  def medium
    detail(member(1).merge("duration" => 14, "audio_version" => "audio-1", "audio_url" => "https://files.faqieh.com/1.webm",
      "transcripts" => [{"language" => "ar", "updated_at" => "2026-10-21T12:00:00.123456Z"}],
      "speakers" => [{"id" => 2, "name" => "Speaker", "image_urls" => {"thumb" => "speaker"}}],
      "channels" => [{"id" => 3, "name" => "Channel", "profile_urls" => {"card" => "channel"}}]))
  end

  def test_only_attached_pictures_with_unavailable_variants_need_retrying
    details = medium
    details["data"]["thumbnail_urls"] = nil
    details["data"]["speakers"].first["image_urls"] = {"card" => nil, "thumb" => nil}
    @responses << details
    record = @catalog.manifest("media", 1)
    refute record["image_pending"]
    assert record.dig("speakers", 0, "image_pending")
    refute record.dig("channels", 0, "image_pending")

    details = playlist
    details["data"]["thumbnail_urls"] = {"card" => nil}
    @responses.push(details, page([]))
    assert @catalog.manifest("playlist", 1)["image_pending"]
  end

  def test_media_metadata_survives_reopen_without_changing_an_existing_checkpoint
    @responses << medium
    record = @catalog.manifest("media", 1)
    assert_equal ["/api/v1/media/1", {"embed" => "speakers,channels,download"}], @requests.fetch(0)
    assert_equal "https://files.faqieh.com/1.webm", record.dig("audio", "url")
    assert_equal "audio/webm; codecs=opus", record.dig("audio", "type")
    save(record)
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    save(media(2).merge("checkpoint" => 14))
    assert_equal 7, @library.get("checkpoint").to_i
    local = JSON.parse(@library.saved(1).fetch("metadata"))
    refute local.key?("audio")
    assert_equal "speaker", local.dig("speakers", 0, "image")
    assert_equal "channel", local.dig("channels", 0, "image")
    assert_equal({"ar" => "2026-10-21T12:00:00.123456Z"}, local["transcripts"])
  end

  def test_sparse_pages_keep_the_first_checkpoint_and_skip_only_unavailable_audio
    first = (1..100).map { member(it) }
    first.last["download"] = nil
    @responses.push(playlist, page(first, total: 102, following: 2),
      page([member(101, nil), member(102, nil)], number: 2, total: 102))
    record = @catalog.manifest("playlist", 1)
    assert_equal "cover", record["image"]
    assert_equal "v1", record.fetch("playlist_version")
    assert_equal [101, 102], record["media"].last(2).map { it.fetch("position") }
    assert_equal({count: 101, total: 102, skipped: 1, bytes: 808}, @library.describe_batch(record))
    @library.store_playlist(record, confirm: true)
    assert_equal 7, @library.get("checkpoint").to_i
    assert_nil @library.item(100)
    assert_equal "audio/webm", @library.item(102)["type"]
    assert_equal %w[/api/v1/playlists/1 /api/v1/media /api/v1/media], @requests.map(&:first)
    assert_equal %w[1 2], @requests.drop(1).map { it.last["page"] }
    assert_equal %w[1 position download 100], @requests.last.last.values_at("playlist_id", "sort", "embed", "per_page")
  end

  def test_same_size_reorder_restarts_without_applying_mixed_membership
    @responses.push(playlist, page([member(1),member(2)], total: 4, following: 2),
      page([member(3),member(5)], total: 4, number: 2, version: "v2"),
      playlist, page([member(9),member(2),member(3),member(5)], version: "v2"))
    record = @catalog.manifest("playlist", 1)
    assert_equal [9, 2, 3, 5], record["media"].map { it.fetch("id") }
  end

  def test_unusable_audio_is_skipped_without_blocking_confirmation_or_refresh
    rows = (1..5).map { member(it) }
    rows[1]["download"]["bytes"] = 0
    rows[2]["download"]["content_type"] = nil
    rows[3]["download"]["content_type"] = "audio/aac"
    rows[4]["download"].delete("content_type")
    @responses.push(playlist, page(rows))
    record = @catalog.manifest("playlist", 1)
    assert_equal({count: 1, total: 5, skipped: 4, bytes: 8}, @library.describe_batch(record))
    @library.store_playlist(record, confirm: true)
    assert_equal [1], @library.run("SELECT id FROM media").map { it["id"] }

    rows[1] = member(2, 7)
    @responses.push(playlist, page(rows, version: "v2"))
    @library.store_playlist(@catalog.manifest("playlist", 1, refresh: true), confirm: false)
    assert_equal [7, 1, 1], @library.first("SELECT * FROM members WHERE media_id=2").values_at("position", "eligible", "added")
    assert_nil @library.item(2)
    rows.last(3).each do |bad|
      @responses << detail(medium.fetch("data").merge("download" => bad["download"]))
      assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("media", 1) }
    end
  end

  def test_repeated_drift_partial_results_and_duplicate_ids_never_replace_a_playlist
    2.times do
      @responses.push(playlist, page([member(1)], total: 2, following: 2),
        page([member(2)], number: 2, total: 2, version: "changed"))
    end
    assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("playlist", 1) }
    [page([member(1)], total: 2), page([member(1),member(1)]), page([], following: 1)].each do |bad|
      @responses.push(playlist, bad)
      assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("playlist", 1) }
    end
  end

  def test_invalid_json_containers_cannot_crash_the_worker_or_clear_transcripts
    [medium.merge("data" => nil), medium.merge("meta" => nil),
     detail(medium.fetch("data").merge("transcripts" => nil)),
     detail(medium.fetch("data").merge("speakers" => [nil]))].each do |bad|
      @responses << bad
      assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("media", 1) }
    end
    @responses.push(playlist, page([]).merge("pagination" => nil))
    assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("playlist", 1) }
  end

  def test_invalid_scalar_values_never_reach_sqlite
    [ ["speakers", 0, "id"], ["channels", 0, "name"], ["transcripts", 0, "updated_at"],
      ["download", "checksum"], ["revision"] ].each do |path|
      bad = medium
      bad.dig("data", *path[0...-1])[path.last] = []
      @responses << bad
      assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("media", 1) }
    end
  end

  def test_malformed_urls_and_metadata_are_rejected_during_lookup
    [ {"audio_url" => "not a url"}, {"audio_url" => "https://unknown.example/example.webm"},
      {"duration" => {}}, {"published_at" => []} ].each do |invalid|
      @responses << detail(medium.fetch("data").merge(invalid))
      assert_raises(Faqieh::Catalog::Failure) { @catalog.manifest("media", 1) }
    end
  end

  def test_null_segments_do_not_discard_usable_text_or_replace_an_existing_transcript
    save(media(1))
    worker = Faqieh::Downloads.new(@library, @catalog, active: -> { true })
    record = media(1).merge("transcripts" => {"ar" => "first"})
    partial = {"medium_id" => 1, "language" => "ar", "segments" => [segment(1, nil), segment(6, "درس")]}
    @responses << {"data" => partial, "meta" => {"audio_version" => "audio-1", "updated_at" => "first"}}
    assert worker.transcripts(record)
    assert_equal 6, @library.search("درس").first["start"]
    record["transcripts"]["ar"] = "second"
    3.times do
      @responses << {"data" => partial.merge("segments" => [segment(1, nil), segment(3, " ")]),
                     "meta" => {"audio_version" => "audio-1", "updated_at" => "second"}}
    end
    refute worker.transcripts(record)
    assert_equal 6, @library.search("درس").first["start"]
    assert_equal "first", @library.first("SELECT revision FROM transcripts")["revision"]
  end

  def test_transcript_retries_verify_both_versions_before_indexing
    save(media(1))
    @library.index(1, "en", [segment(2, "original")], "e0")
    worker = Faqieh::Downloads.new(@library, @catalog, active: -> { true })
    pending = JSON.parse(@library.saved(1)["metadata"])
    data = {"medium_id"=>1, "language"=>"ar", "segments"=>[segment(120, "replacement")]}
    [["audio-2", "a1"], ["audio-1", "a2"]].each do |version, revision|
      @responses << {"data" => data, "meta"=>{"audio_version"=>version, "updated_at"=>revision}}
      refute worker.transcripts(pending)
      assert_empty @library.search("replacement")
      assert_equal [2], @library.search("original").map { it["start"] }
      assert_equal "download", @requests.last.last["embed"]
    end
  end

  def test_equal_size_without_checksums_cannot_retime_a_saved_recording
    original = media(1)
    original["audio"]["checksum"] = nil
    save(original)
    @library.index(1, "en", [segment(2, "original")], "e0")
    refute @library.update_metadata(original.merge("audio_version" => "replacement"))
    assert_equal "audio-1", JSON.parse(@library.saved(1)["metadata"])["audio_version"]
    assert_equal [2], @library.search("original").map { it["start"] }
    assert @library.update_metadata(original)
  end

  def test_only_background_lookups_request_the_refresh_quota_including_playlist_pages
    @responses.push(medium, medium, playlist, page([]))
    save(media(1).merge("checkpoint" => 1))
    @library.run("INSERT INTO changes(kind,resource_id,revision) VALUES ('media',1,'r1')")
    Faqieh::Feed.new(@library, @catalog, active: -> { true }) { }.tick(10)
    assert_equal "https://files.faqieh.com/1.webm", @catalog.stream_source(1).to_s
    assert_empty @catalog.manifest("playlist", 1, refresh: true)["media"]
    assert_equal ["1", nil, "1", "1"], @requests.map { it.last["refresh"] }
  end
end
