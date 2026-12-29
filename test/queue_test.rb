require_relative "test_helper"

class QueueTest < DesktopTest
  def playlist(id, ids, missing: [])
    rows = ids.each_with_index.map do |key, index|
      row = media(key).merge("position" => index + 1)
      row["audio"] = nil if missing.include?(key)
      row
    end
    {"id" => id, "title" => "Playlist #{id}", "media" => rows, "playlist_version" => "first"}
  end

  def downloads(free: 10**10)
    device = Object.new
    device.define_singleton_method(:free_bytes) { |_| free }
    Faqieh::Downloads.new(@library, nil, device:, active: -> { true })
  end

  def test_explicit_work_ends_the_storage_backoff_but_connectivity_checks_do_not
    batch = downloads
    list = playlist(10, [2])
    actions = [
      -> { batch.add(media(1)) },
      -> { batch.offer(list, batch.offer(list).fetch(:confirmation)) },
      -> { batch.control("pause", 1) },
      -> { batch.retry_storage }
    ]
    waiting = Queue.new
    batch.instance_variable_get(:@idle).define_singleton_method(:wait) do |lock, seconds|
      waiting << seconds
      super(lock, seconds)
    end
    actions.each_with_index do |action, generation|
      worker = Thread.new { batch.send(:wait_for_storage, 300, generation) }
      assert_operator waiting.pop(timeout: 3), :>, 290
      batch.wake
      assert_operator waiting.pop(timeout: 3), :>, 290
      action.call
      assert worker.join(3), "storage delay survived explicit work"
    ensure
      batch.retry_storage if worker&.alive?
      worker&.join(3)
    end
  end

  def test_confirmation_deduplicates_and_no_transfer_starts_during_estimate
    (1..12).each { save(media(it)) }
    batch = downloads
    record = playlist(10, 1..80)
    offer = batch.offer(record)
    assert_equal [68, 68 * 8, 0], offer.values_at(:count, :bytes, :skipped)
    assert_nil batch.next_job
    assert_nil @library.playlist(10)
    assert batch.offer(record, offer[:confirmation])[:accepted]
    assert_equal 1, @library.queue_count
    assert_equal 68, @library.queue.first["children"].size
    @library.enqueue(media(90))
    @library.enqueue(media(91))
    assert_equal 3, @library.queue_count
    assert_equal 90, batch.next_job["id"]
    batch.control("pause", 90)
    assert_equal 91, batch.next_job["id"]
    batch.control("cancel", 91)
    assert_equal 13, batch.next_job["id"]
  end

  def test_playlist_changed_between_preview_and_confirmation_requires_a_fresh_offer
    queue = downloads
    record = playlist(10, [1, 2], missing: [1])
    record["media"].last["audio"]["checksum"] = nil
    preview = queue.offer(record)
    replacement = playlist(10, [1, 2], missing: [2]).merge("playlist_version" => "second")
    replacement["media"].first["audio"]["checksum"] = nil
    updated = queue.offer(replacement, preview.fetch(:confirmation))
    refute_equal preview[:confirmation], updated.fetch(:confirmation)
    assert_nil @library.playlist(10)
    assert queue.offer(replacement, updated[:confirmation])[:accepted]
    assert_equal 1, queue.next_job["id"]
  end

  def test_backoff_still_needs_permission_to_resume_on_a_metered_connection
    queue = downloads
    @library.enqueue(media(1))
    @library.run("UPDATE media SET retry_at=?", Time.now.to_i + 60)
    assert_nil queue.next_job
    assert queue.pending?
    queue.control("pause", 1)
    refute queue.pending?
  end

  def test_metered_consent_applies_only_to_the_existing_connection_and_queue
    gate = Faqieh::MeteredQueue.new
    @library.enqueue(media(1))
    queue = downloads
    gate.connect(queue, true)
    first = gate.approval
    assert gate.prompt?
    gate.respond(first, false)
    gate.connect(queue, nil)
    refute gate.prompt?
    assert_equal first, gate.approval
    gate.connect(queue, true, reconnect: true)
    gate.respond(first, true)
    assert gate.prompt?
    second = gate.approval
    gate.connect(downloads, true)
    gate.respond(second, true)
    assert gate.prompt?
    gate.respond(gate.approval, true)
    assert_nil gate.approval
    gate.connect(queue, true)
    queue.control("cancel", 1)
    gate.reconcile
    assert_nil gate.approval
  end

  def test_space_before_start_and_skipped_audio
    batch = downloads
    record = playlist(10, 1..80, missing: [1, 2, 3, 4, 5])
    assert_equal [75, 5], batch.offer(record).values_at(:count, :skipped)
    record = playlist(10, [1])
    record["media"].first["audio"]["bytes"] = 8_000_000_000
    batch = downloads(free: 5_000_000_000)
    error = assert_raises(Faqieh::Downloads::NoSpace) { batch.offer(record) }
    assert_equal 3_000_000_000, error.shortfall
    assert_nil batch.next_job
  end

  def test_offline_groups_require_saved_media
    @library.store_playlist(playlist(1, [1]), confirm: true)
    @library.update_metadata(media(1).merge("speakers"=>[{"id"=>18,"name"=>"Reader"}]))
    assert_empty @library.available("speakers", [18])
    assert_empty @library.available("playlists", [1])
    @library.control_list(1, "cancel")
    @library.store_playlist(playlist(1, [1,2]), confirm: false)
    assert_empty @library.collection("playlists")
    assert_empty @library.additions
    assert_empty Faqieh::Search.new(@library, "", {}).choices("playlists")
    save(media(1))
    assert_equal [1], @library.available("playlists", [1])
    assert_equal 1, @library.additions.first["n"]
    @library.remove([1])
    assert_empty @library.collection("playlists")
    assert_empty @library.additions
  end

  def test_cancel_preserves_completed_media_and_other_requests
    save(media(1))
    @library.store_playlist(playlist(1, [1, 2, 3, 4]), confirm: true)
    @library.store_playlist(playlist(2, [3, 4]), confirm: true)
    [2,3].each { @library.complete(it, "digest") }
    @library.control_list(1, "cancel")
    assert_equal 1, @library.queue_count
    assert_equal [2], @library.removable(1)
    @library.remove(@library.removable(1), 1)
    assert @library.saved(1)
    refute @library.saved(2)
    assert @library.saved(3)
    assert @library.item(4)
  end

  def test_bulk_removal_counts_shared_bytes_once
    [1,2,3].each { save(media(it)) }
    @library.store_playlist(playlist(8, [1,2]), confirm: true)
    @library.store_playlist(playlist(9, [2,3]), confirm: true)
    (1..3).each { @library.run("INSERT INTO pictures VALUES ('media',?, 'url',?, 'image/png',20)", it, "a" * 64) }
    assert_equal 16, @library.removal([1,2])[:bytes]
    assert_equal 44, @library.removal([1,2,3])[:bytes]
    assert_equal ["Playlist 8","Playlist 9"], @library.removal([2])[:playlists].sort
    @library.remove([1,2])
    assert @library.saved(3)
    assert @library.picture("media",3,"url")
    assert_nil @library.saved(2)
  end
  def test_child_controls_only_change_the_selected_owner
    [1,2].each { @library.store_playlist(playlist(it, [1,2]), confirm: true) }
    q = downloads
    q.control("pause", 1, owner: 1)
    assert_equal "queued", @library.item(1)["state"]
    q.control("pause", 1, owner: 2)
    assert_equal "paused", @library.item(1)["state"]
    q.add(media(1))
    assert_equal "queued", @library.item(1)["state"]
    q.control("cancel", 1, owner: 2)
    assert_equal 1, @library.item(1)["individual"]
    q.control("cancel", 1)
    assert_equal "paused", @library.item(1)["state"]
    q.control("cancel", 1, owner: 1)
    assert_nil @library.item(1)
  end

  def test_new_ownership_and_unlinking_recompute_worker_eligibility
    @library.store_playlist(playlist(1, [1]), confirm: true)
    @library.control_list(1, "pause")
    assert_equal "paused", @library.item(1)["state"]
    @library.store_playlist(playlist(2, [1]), confirm: true)
    assert_equal "queued", @library.item(1)["state"]
    @library.remove([], 2)
    assert_equal "paused", @library.item(1)["state"]
    @library.store_playlist(playlist(1, []), confirm: false)
    assert_nil @library.item(1)
  end

  def test_retry_checks_remaining_bytes_and_resets_attempts
    @library.enqueue(media(1))
    @library.run("UPDATE media SET state='failed',attempts=4,bytes=3 WHERE id=1")
    q = downloads
    record = playlist(2, [1])
    offer = q.offer(record)
    assert_equal 5, offer[:bytes]
    q.offer(record, offer[:confirmation])
    assert_equal 0, q.next_job["attempts"]
  end
end
