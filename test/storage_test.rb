require_relative "test_helper"

class StorageTest < DesktopTest
  def mount
    @library.close
    @storage = Faqieh::Storage.new(@profile, nil, active: -> { false })
  end

  def teardown
    @storage&.stop
    super
  end

  def test_interrupted_catalog_and_recovery_writes_are_rolled_back_on_open
    save
    @library.index(268454, "en", [segment(12, "original")], "v1")
    @library.close
    script = <<~RUBY
      require "sqlite3"
      db = SQLite3::Database.new(ARGV.fetch(0))
      db.execute("PRAGMA cache_size=3")
      db.execute("BEGIN IMMEDIATE")
      db.execute("UPDATE " + ARGV.fetch(1) + " SET title=zeroblob(512000)")
      exit! 0
    RUBY
    {"library.sqlite3"=>"media", "recovery.sqlite3"=>"copy_media"}.each do |name, table|
      file = File.join(@profile.library_path, name)
      system(RbConfig.ruby, "-e", script, file, table, exception: true)
      assert_raises(SQLite3::ReadOnlyException) do
        SQLite3::Database.new(file, readonly: true) { |db| db.get_first_value("SELECT title FROM #{table}") }
      end
    end
    mount
    assert_nil @storage.issue
    assert_equal media["title"], @storage.library.saved(268454)["title"]
    assert_equal media["title"], @storage.library.first("SELECT title FROM recovery.copy_media")["title"]
    assert_equal [12], @storage.library.search("original").map { it["start"] }
  end

  def test_disconnection_never_creates_a_replacement_at_the_same_path
    save
    mount
    folder = @profile.library_path
    # Windows cannot rename a directory while SQLite holds open files inside it.
    @storage.stop if Gem.win_platform?
    File.rename(folder, "#{folder}.offline")
    @storage.poll
    refute File.exist?(folder)
    assert_equal "missing", @storage.issue
    refute @storage.library.any?
    Faqieh::Library.new(folder).close
    generation = @storage.generation
    @storage.poll
    assert_equal "missing", @storage.issue
    assert_equal generation, @storage.generation
    File.rename(folder, "#{folder}.other")
    File.rename("#{folder}.offline", folder)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
  end

  def test_switch_move_and_read_only_access
    save
    @library.index(268454, "ar", [segment(56, "المكتبة")], "a")
    @library.enqueue(media(10))
    FileUtils.mkdir_p(@library.folder(10))
    File.write(@library.partial(10), "abc")
    @profile.set("private", "private profile data")
    original = @profile.library_path
    external = File.join(@dir, "external")
    Faqieh::Library.new(external).close
    mount
    @storage.open(external)
    refute @storage.library.any?
    assert_equal 0, @storage.library.queue_count
    File.chmod(0o444, File.join(original, "library.sqlite3"))
    @storage.open(original)
    assert @storage.library.read_only?
    assert_equal [56], @storage.library.search("المكتبة").map { it["start"] }
    assert_equal 1, @storage.library.queue_count
    File.chmod(0o600, File.join(original, "library.sqlite3"))
    @storage.poll
    refute @storage.library.read_only?
    File.chmod(0o444, @storage.library.audio(@storage.library.saved(268454))) unless Gem.win_platform?
    @storage.move(external)
    moved = @profile.library_path
    assert_equal File.join(File.realpath(external), "Faqieh Library"), moved
    refute File.exist?(@library.audio(@storage.library.saved(268454)))
    assert_equal "abc", File.read(@storage.library.partial(10))
    assert_equal "abcdefgh", File.read(@storage.library.audio(@storage.library.saved(268454)))
    assert_nil @storage.library.get("private")
    fresh = Faqieh::Profile.new(File.join(@dir,"fresh"))
    portable = Faqieh::Storage.new(fresh, nil, active: -> { false })
    assert_raises(Faqieh::Storage::Blocked) { portable.open(moved) }
    @storage.stop
    portable.open(moved)
    assert_equal "المكتبة", portable.library.search("المكتبة").first["body"]
  ensure
    portable&.stop
    fresh&.close
  end

  def test_an_interrupted_two_file_commit_needs_its_original_mount_path
    save
    folder = @profile.library_path
    journal = File.join(folder, "library.sqlite3-mjABC123")
    File.binwrite(journal, File.join(@dir, "previous", "library.sqlite3-journal") + "\0")
    original = File.join(@dir, "previous", File.basename(journal))
    trailer = [original.bytesize, original.bytes.sum].pack("NN") + "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7".b
    File.binwrite(File.join(folder, "library.sqlite3-journal"), original.b + trailer)
    mount
    assert_equal "journal_path", @storage.issue
    assert_equal File.join(@dir, "previous"), @storage.journal_path
    assert File.exist?(journal)
    File.unlink(journal)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
  end

  def test_unreferenced_super_journal_does_not_block_a_relocated_library
    save
    journal = File.join(@profile.library_path, "library.sqlite3-mjOLD")
    File.binwrite(journal, "/previous/library.sqlite3-journal\0")
    File.binwrite(File.join(@profile.library_path, "library.sqlite3-journal"), "\0" * 1024)
    mount
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
  end

  def test_restore_repairs_an_empty_registered_catalog
    save
    @profile.set("library_id", @library.get("uuid"))
    @library.close
    file = File.join(@profile.library_path, "library.sqlite3")
    File.truncate(file, 0)
    mount
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
    assert_equal 1, Dir["#{file}.damaged-*"].size
  end

  def test_catalog_truncation_is_reported_on_the_next_poll
    save
    mount
    # Windows denies external truncation of an open SQLite file. Release
    # the handles there, retaining the mounted identity for the same poll.
    @storage.stop if Gem.win_platform?
    File.truncate(File.join(@profile.library_path, "library.sqlite3"), 0)
    @storage.poll
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert @storage.library.saved(268454)
  end

  def test_an_already_failed_worker_cannot_split_the_profile_and_active_library
    mount
    @storage.downloads.stop
    worker = Thread.new do
      Thread.current.report_on_exception = false
      raise TypeError, "stopped unexpectedly"
    end
    assert_raises(TypeError) { worker.join }
    @storage.downloads.instance_variable_set(:@thread, worker)
    external = File.join(@dir, "external")
    Faqieh::Library.new(external).close
    _, warnings = capture_io { @storage.open(external) }
    assert_match(/TypeError/, warnings)
    assert_equal @profile.library_path, @storage.library.directory
    assert_equal @profile.get("library_id"), @storage.library.get("uuid")
  end

  def test_the_worker_reports_corruption_and_stops_before_repeating_a_transfer
    mount
    worker = @storage.downloads
    attempts = Queue.new
    worker.define_singleton_method(:next_job) { {"id"=>1} }
    worker.define_singleton_method(:transfer) do |_|
      attempts << true
      raise SQLite3::CorruptException
    end
    worker.define_singleton_method(:ready?) { true }
    worker.wake
    assert attempts.pop(timeout: 3)
    refute attempts.pop(timeout: 1.5)
    @storage.poll
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert_nil @storage.issue
  end

  def test_restore_keeps_a_healthy_catalog_when_only_the_attached_backup_failed
    save
    mount
    @storage.damaged
    path = @profile.library_path
    File.write(File.join(path, "recovery.sqlite3"), "broken")
    @storage.restore
    assert_nil @storage.issue
    assert_empty Dir[File.join(path, "library.sqlite3.damaged-*")]
    assert_equal 268454, @storage.library.first("SELECT id FROM recovery.copy_media")["id"]
  end

  def test_a_failed_create_can_be_retried_without_removing_an_existing_folder
    save
    mount
    once = true
    @profile.define_singleton_method(:transaction) do |&action|
      if once
        once = false
        raise Errno::ENOSPC
      end
      super(&action)
    end
    assert_raises(Errno::ENOSPC) { @storage.create(@dir) }
    assert @storage.library.any?
    assert_empty Dir[File.join(@dir, "Faqieh Library*")]
    @storage.create(@dir)
    refute @storage.library.any?
  end

  def test_incomplete_first_setup_is_preserved_and_retried
    @library.close
    folder = @profile.library_path
    File.unlink(File.join(folder, "recovery.sqlite3"))
    catalog = File.join(folder, "library.sqlite3")
    File.truncate(catalog, 0)
    SQLite3::Database.new(catalog) { it.execute("CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT)") }
    mount
    assert_nil @storage.issue
    assert_equal @storage.library.get("uuid"), @profile.get("library_id")
    assert_nil @profile.get("library")
    assert_equal 1, Dir["#{catalog}.damaged-*"].size
  end

  def test_an_empty_backup_is_rebuilt_from_an_initialized_catalog
    save
    @library.close
    backup = File.join(@profile.library_path, "recovery.sqlite3")
    File.truncate(backup, 0)
    mount
    assert_nil @storage.issue
    assert_equal 268454, @storage.library.first("SELECT id FROM recovery.copy_media")["id"]
    assert_equal 1, Dir["#{backup}.damaged-*"].size
  end

  def test_a_damaged_later_page_of_the_backup_is_rebuilt_before_writes
    save
    @library.close
    backup = File.join(@profile.library_path, "recovery.sqlite3")
    SQLite3::Database.new(backup) do |db|
      page = db.get_first_value("SELECT rootpage FROM sqlite_schema WHERE name='copy_media'")
      offset = (page - 1) * db.get_first_value("PRAGMA page_size")
      File.binwrite(backup, "broken", offset)
    end
    mount
    assert_nil @storage.issue
    @storage.library.run("UPDATE media SET title='Repaired'")
    assert_equal "Repaired", @storage.library.first("SELECT title FROM recovery.copy_media")["title"]
    assert_equal 1, Dir["#{backup}.damaged-*"].size
  end

  def test_a_new_library_after_drive_loss_requires_a_separate_unused_destination
    save
    mount
    path = @profile.library_path
    @storage.stop
    File.rename(path, "#{path}.gone")
    mount
    assert_equal "missing", @storage.issue
    @storage.create(@dir)
    refute File.exist?(path)
    assert_nil @storage.issue
    refute @storage.library.any?
    assert_raises(Faqieh::Storage::Blocked) { @storage.create(@dir) }
    @storage.open("#{path}.gone")
    assert @storage.library.saved(268454)
  end

  def test_failure_to_clear_the_source_does_not_reverse_or_misreport_a_committed_move
    save
    mount
    # macOS exposes /private/var through /var. Moves use the canonical path.
    previous = File.realpath(@profile.library_path)
    @storage.define_singleton_method(:clear_source) { |*| raise Errno::EACCES }
    @storage.move(@dir)
    assert_equal previous, @profile.get("move_leftover")
    assert_equal File.join(File.realpath(@dir), "Faqieh Library"), @profile.library_path
    assert @storage.library.saved(268454)
    assert_nil @storage.issue
    @storage.open(previous)
    assert_nil @profile.get("move_leftover")
    assert_nil @profile.get("library")
    generation = @storage.generation
    @storage.open(@profile.library_path)
    assert_equal generation, @storage.generation
  end

  def test_a_partly_cleaned_source_cannot_be_opened_as_a_complete_library
    save
    mount
    previous = @profile.library_path
    @storage.define_singleton_method(:each_copy) do |from, target, **options, &block|
      if moving == "finish"
        yield_path = File.join(Faqieh::Library.media_path(268454), "audio.webm")
        block.call(File.join(from, yield_path), File.join(target, yield_path))
        raise Errno::EACCES
      end
      super(from, target, **options, &block)
    end
    @storage.move(@dir)
    refute File.exist?(File.join(previous, "library.sqlite3"))
    assert_raises(ArgumentError) { @storage.open(previous) }
    assert @storage.library.saved(268454)
  end

  def test_retry_preserves_and_identifies_unverified_files_in_interrupted_copies
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    File.write(File.join(staging, "different"), "keep me")
    FileUtils.cp(File.join(from, "library.sqlite3"), staging)
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging), staging:))
    @profile.set("language", "en")
    notice = Faqieh::View.new(@storage.library, @profile, false).render("/downloads", {})
    assert_includes notice, "copy is incomplete"
    refute_includes notice, "open the completed copy"
    error = assert_raises(Faqieh::Storage::Blocked) { @storage.open(staging) }
    assert_equal "move_incomplete", error.message
    @storage.move(@dir)
    assert_equal target, @profile.library_path
    assert_equal "keep me", File.read(File.join(staging, "different"))
    refute File.exist?(File.join(staging, "library.sqlite3"))
    page = Faqieh::View.new(@storage.library, @profile, false).render("/downloads", {})
    assert_includes page, staging
  end

  def test_a_locked_partial_copy_does_not_prevent_a_fresh_move
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    FileUtils.cp(File.join(from, "library.sqlite3"), staging)
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging), staging:))
    @storage.define_singleton_method(:clear_source) do |folder, copy|
      raise Errno::EACCES if folder == staging
      super(folder, copy)
    end
    @storage.move(@dir)
    assert_equal staging, @profile.get("move_partial")
    assert_equal target, @profile.library_path
    assert @storage.library.saved(268454)
  end

  def test_a_divergent_completed_copy_cannot_replace_the_original_after_restart
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    Dir.mkdir(target)
    @storage.send(:copy_files, from, target)
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, target), staging: "#{target}.unused.part"))
    @storage.stop
    mount
    @storage.library.set("example", "new")
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.open(target) }.message
    assert_equal "new", @storage.library.get("example")
    assert File.directory?(target)
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(elsewhere)
    @storage.move(elsewhere)
    retired = File.join(@dir, "retired")
    File.rename(target, retired)
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(retired) }.message
    assert_equal "new", @storage.library.get("example")
  end

  def test_retry_recognizes_a_verified_copy_after_the_final_rename
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    Dir.mkdir(target)
    @storage.send(:copy_files, from, target)
    File.write(File.join(from, ".DS_Store"), "keep")
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, target), staging: "#{target}.unused.part"))
    @storage.stop
    # The drive can come back with a different directory identity.
    File.rename(target, "#{target}.before-remount")
    FileUtils.cp_r("#{target}.before-remount", target)
    mount
    @storage.move(@dir)
    assert_equal target, @profile.library_path
    assert @storage.library.saved(268454)
    assert_nil @profile.get("move_copy")
    assert_equal "keep", File.read(File.join(from, ".DS_Store"))
    refute File.exist?(File.join(target, ".DS_Store"))
  end

  def test_a_failed_mkdir_leaves_no_notice_and_does_not_retire_an_earlier_move
    save
    mount
    invalid = File.join(@dir, "not-a-folder")
    File.write(invalid, "file")
    assert_raises(SystemCallError) { @storage.move(invalid) }
    assert_nil @profile.get("move_copy")
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    Dir.mkdir(target)
    @storage.send(:copy_files, from, target)
    pending = JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, target), staging: "#{target}.123.part")
    @profile.set("move_copy", pending)
    @storage.stop
    mount
    assert_raises(SystemCallError) { @storage.move(invalid) }
    assert_equal pending, @profile.get("move_copy")
    assert_nil @profile.get("move_partial")
    assert_nil @profile.get("move_retired")
    @storage.move(@dir)
    assert_equal target, @profile.library_path
    assert @storage.library.saved(268454)
  end

  def interrupted_move
    save(media(1))
    mount
    from = File.realpath(@profile.library_path)
    drive = File.join(File.realpath(@dir), "drive")
    target = File.join(drive, "Faqieh Library")
    FileUtils.mkdir_p(target)
    @storage.send(:copy_files, from, target)
    @profile.set("move_copy", JSON.generate(from:, target:, staging: "#{target}.123.part",
      id: @profile.get("library_id"), identity: @storage.send(:identity, target)))
    @storage.stop
    drive
  end

  def test_failed_copy_to_another_destination_keeps_the_previous_move_resumable
    drive = interrupted_move
    pending = @profile.get("move_copy")
    @profile.set("move_partial", "earlier notice")
    mount
    @storage.define_singleton_method(:copy_files) { |*| raise Errno::ENOSPC }
    assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    assert_equal pending, @profile.get("move_copy")
    assert_equal "earlier notice", @profile.get("move_partial")
    assert_nil @profile.get("move_retired")
    @storage.move(drive)
    assert_equal File.join(drive, "Faqieh Library"), @profile.library_path
    assert @storage.library.saved(1)
  end

  def test_reconnecting_a_retired_copy_at_the_current_drive_path_cannot_activate_it
    drive = interrupted_move
    File.rename(drive, "#{drive}.first")
    Dir.mkdir(drive)
    mount
    @storage.move(drive)
    @library = @storage.library
    save(media(2))
    @storage.stop
    File.rename(drive, "#{drive}.second")
    File.rename("#{drive}.first", drive)
    mount
    assert_equal "move_incomplete", @storage.issue
    refute @storage.library.mounted?
    File.rename(drive, "#{drive}.first")
    File.rename("#{drive}.second", drive)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(1)
    assert @storage.library.saved(2)
  end

  def test_a_reused_folder_number_cannot_lock_out_the_registered_library
    save
    mount
    path = File.realpath(@profile.library_path)
    retired = [@storage.send(:identity, path), @profile.get("library_id"), File.join(@dir, "old", "Faqieh Library.123.part")]
    @profile.set("move_retired", JSON.generate([retired]))
    @storage.stop
    mount
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
  end

  def test_only_the_verified_copy_can_return_at_a_reused_mount_path_with_new_file_ids
    drive = interrupted_move
    File.rename(drive, "#{drive}.first")
    Dir.mkdir(drive)
    mount
    @storage.move(drive)
    @library = @storage.library
    save(media(2))
    @storage.stop
    File.rename(drive, "#{drive}.second")
    FileUtils.cp_r("#{drive}.first", drive)
    mount
    assert_equal "move_incomplete", @storage.issue
    refute @storage.library.mounted?
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(@profile.library_path) }.message
    File.rename(drive, "#{drive}.old")
    @storage.poll
    assert_equal "missing", @storage.issue
    FileUtils.cp_r("#{drive}.second", drive)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(2)
    @storage.stop
    File.rename(drive, "#{drive}.current")
    FileUtils.cp_r("#{drive}.first", drive)
    @storage.poll
    assert_equal "move_incomplete", @storage.issue
    refute @storage.library.mounted?
  end

  def test_a_failed_write_of_the_staging_notice_leaves_it_for_the_next_start
    save
    staging = File.join(@dir, "Faqieh Library.123.part")
    Dir.mkdir(staging)
    intent = JSON.generate([staging, File.stat(@dir).then { [it.dev, it.ino] }])
    @profile.set("move_mkdir", intent)
    @profile.define_singleton_method(:set) do |key, value|
      if key == "move_partial" && !@failed_once
        @failed_once = true
        raise Errno::ENOSPC
      end
      super(key, value)
    end
    mount
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
    assert_equal intent, @profile.get("move_mkdir")
    @storage.stop
    mount
    assert_nil @profile.get("move_mkdir")
    assert_equal staging, @profile.get("move_partial")
  end

  def interrupt_verified_move
    save
    mount
    target = File.join(File.realpath(@dir), "Faqieh Library")
    # Model losing power after the rename and before committing the profile.
    @profile.define_singleton_method(:transaction) do |&change|
      if !@interrupted && File.file?(File.join(target, "library.sqlite3"))
        @interrupted = true
        raise Errno::ENOSPC
      end
      super(&change)
    end
    @storage.define_singleton_method(:discard_copy) { |*| false }
    assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    assert_equal JSON.parse(@profile.get("move_copy"))["token"], @storage.send(:copy_token, target)
    @storage.stop
    mount
    target
  end

  def test_a_verified_copy_can_resume_and_move_again_after_the_final_rename
    target = interrupt_verified_move
    original = File.binread(File.join(target, "library.copy"))
    File.write(File.join(target, "library.copy"), "another copy")
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
    File.binwrite(File.join(target, "library.copy"), original)
    @storage.move(@dir)
    assert_equal target, @profile.library_path
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(elsewhere)
    @storage.move(elsewhere)
    refute File.exist?(File.join(target, "library.copy"))
    assert_nil @profile.get("move_leftover")
    refute_equal original, File.binread(File.join(@profile.library_path, "library.copy"))
    assert @storage.library.saved(268454)
  end

  def test_a_retired_move_is_identified_after_both_a_rename_and_a_remount
    target = interrupt_verified_move
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(elsewhere)
    @storage.move(elsewhere)
    retired = File.join(@dir, "returned")
    FileUtils.cp_r(target, retired)
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(retired) }.message
    assert @storage.library.saved(268454)
  end

  def test_a_changed_staging_identity_prevents_activation_and_cleanup
    save
    mount
    @storage.define_singleton_method(:copy_files) do |from, to|
      super(from, to)
      File.binwrite(File.join(to, "library.id"), "different folder")
    end
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
    partial = JSON.parse(@profile.get("move_copy")).fetch("staging")
    refute File.exist?(File.join(partial, "library.copy"))
    @storage.stop
    mount
    @storage.move(@dir)
    assert @storage.library.saved(268454)
    assert_equal "different folder", File.binread(File.join(partial, "library.id"))
    assert File.file?(File.join(partial, "library.sqlite3"))
  end

  def test_existing_identity_file_is_never_overwritten_and_a_refusal_releases_the_lock
    save
    mount
    path = File.join(@dir, "other")
    Faqieh::Library.new(path).close
    marker = File.join(path, "library.id")
    File.write(marker, "personal")
    assert_equal "library_identity", assert_raises(Faqieh::Storage::Blocked) { @storage.open(path) }.message
    assert_equal "personal", File.read(marker)
    assert @storage.library.saved(268454)
    File.rename(marker, "#{marker}.saved")
    @storage.open(path)
    assert_equal File.realpath(path), @profile.library_path
    assert_equal "personal", File.read("#{marker}.saved")
  end

  def test_explicit_open_recovers_a_missing_identity_without_auto_selecting_the_folder
    save
    mount
    path = @profile.library_path
    previous = @profile.get("library_copy")
    File.delete(File.join(path, "library.id"))
    @storage.poll
    assert_equal "library_changed", @storage.issue
    refute @storage.library.mounted?
    @storage.stop
    mount
    assert_equal "library_changed", @storage.issue
    @storage.open(path)
    assert_nil @storage.issue
    refute_equal previous, @profile.get("library_copy")
    assert_equal @profile.get("library_copy"), @storage.send(:copy_identity, path)
    @storage.stop
    mount
    assert @storage.library.saved(268454)
  end

  def test_a_pre_move_backup_restored_at_the_registered_path_requires_explicit_open
    save
    mount
    backup = File.join(@dir, "backup")
    old = @profile.get("library_copy")
    @storage.stop
    FileUtils.cp_r(@profile.library_path, backup)
    mount
    @storage.move(@dir)
    path = @profile.library_path
    @storage.stop
    File.rename(path, "#{path}.moved")
    File.rename(backup, path)
    mount
    @storage.poll
    assert_equal "library_changed", @storage.issue
    refute_equal old, @profile.get("library_copy")
    @storage.open(path)
    assert_equal old, @profile.get("library_copy")
    assert @storage.library.saved(268454)
    @storage.stop
    mount
    assert_nil @storage.issue
  end

  def test_poll_reconnects_the_original_and_explicit_open_can_precede_the_next_poll
    save
    mount
    path = @profile.library_path
    marker = File.join(path, "library.id")
    original = @profile.get("library_copy")
    File.rename(marker, "#{marker}.saved")
    @storage.poll
    assert_equal "library_changed", @storage.issue
    File.rename("#{marker}.saved", marker)
    @storage.poll
    assert_nil @storage.issue
    assert_equal original, @profile.get("library_copy")
    assert @storage.library.saved(268454)

    File.delete(marker)
    @storage.open(path)
    assert_nil @storage.issue
    refute_equal original, @profile.get("library_copy")
    assert @storage.library.saved(268454)
  end

  def test_first_open_recovers_an_empty_identity_from_an_interrupted_write
    save
    marker = File.join(@profile.library_path, "library.id")
    File.write(marker, "")
    mount
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
    assert_match(/\AFaqieh [a-f0-9]{32}\z/, File.read(marker))
  end

  def test_empty_identity_is_rebuilt_from_a_completed_move_receipt
    save
    mount
    @storage.move(@dir)
    original = @profile.get("library_copy")
    marker = File.join(@profile.library_path, "library.id")
    @storage.stop
    File.truncate(marker, 0)
    mount
    assert_nil @storage.issue
    assert_equal "Faqieh #{original}", File.read(marker)
    assert_equal original, @profile.get("library_copy")
    assert @storage.library.saved(268454)
  end

  def test_an_empty_identity_link_is_left_alone
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    other = File.join(@dir, "other")
    Faqieh::Library.new(other).close
    personal = File.join(@dir, "personal")
    File.write(personal, "")
    marker = File.join(other, "library.id")
    File.symlink(personal, marker)
    assert_equal "library_identity", assert_raises(Faqieh::Storage::Blocked) { @storage.open(other) }.message
    assert File.symlink?(marker)
    assert File.zero?(personal)
    assert @storage.library.saved(268454)
  end

  def test_a_legacy_path_only_notice_does_not_block_a_marked_library_after_switching
    save
    mount
    path = File.realpath(@profile.library_path)
    @profile.set("move_retired", JSON.generate([[nil, nil, path]]))
    @storage.create(@dir)
    @storage.open(path)
    assert @storage.library.saved(268454)
  end

  def test_pending_destination_cannot_auto_mount_in_place_of_its_source
    target = interrupt_verified_move
    source = @profile.library_path
    @library = @storage.library
    save(media(2))
    @storage.stop
    File.rename(source, "#{source}.original")
    FileUtils.cp_r(target, source)
    mount
    assert_equal "move_incomplete", @storage.issue
    refute @storage.library.mounted?
    assert_raises(Faqieh::Storage::Blocked) { @storage.open(source) }
    %w[library.id library.copy].each { File.unlink(File.join(source, it)) }
    assert_raises(Faqieh::Storage::Blocked) { @storage.open(source) }
    File.rename(source, "#{source}.other")
    File.rename("#{source}.original", source)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(2)
    refute_nil @profile.get("move_copy")
  end

  def test_explicit_open_can_recover_the_original_while_a_move_is_pending_or_retired
    target = interrupt_verified_move
    original = @profile.library_path
    File.unlink(File.join(original, "library.id"))
    @storage.poll
    assert_equal "library_changed", @storage.issue
    @storage.open(original)
    assert @storage.library.saved(268454)
    assert @profile.get("move_copy")
    destination = File.join(@dir, "another")
    Dir.mkdir(destination)
    @storage.move(destination)
    current = @profile.library_path
    @storage.stop
    %w[library.copy library.id].each { File.unlink(File.join(current, it)) }
    mount
    assert_equal "library_changed", @storage.issue
    @storage.open(current)
    assert @storage.library.saved(268454)
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(target) }.message
  end

  def test_open_preserves_a_damaged_marker_and_repairs_the_library
    save
    path = @profile.library_path
    marker = File.join(path, "library.id")
    File.binwrite(marker, "\0" * 39)
    mount
    assert_equal "library_identity", @storage.issue
    @storage.open(path)
    assert @storage.library.saved(268454)
    assert_equal "\0" * 39, File.binread(Dir["#{marker}.damaged-*"].fetch(0))
    File.write(marker, "Faqieh 1234")
    @storage.poll
    assert_equal "library_identity", @storage.issue
    @storage.open(path)
    assert @storage.library.saved(268454)
    assert_equal 2, Dir["#{marker}.damaged-*"].size
    File.write(marker, "unknown damage")
    @storage.poll
    assert_equal "unknown damage", File.read(marker)
    @storage.open(path)
    assert_includes Dir["#{marker}.damaged-*"].map { File.binread(it) }, "unknown damage"
    assert_match(/\AFaqieh [a-f0-9]{32}\z/, File.read(marker))
  end

  def test_restore_preserves_unknown_identity_bytes_when_it_replaces_the_catalog
    save
    mount
    path = @profile.library_path
    @storage.stop
    File.write(File.join(path, "library.id"), "unknown damage")
    File.truncate(File.join(path, "library.sqlite3"), 0)
    mount
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert @storage.library.saved(268454)
    assert_equal "unknown damage", File.read(Dir[File.join(path, "library.id.damaged-*")].fetch(0))
    @storage.stop
    mount
    assert_nil @storage.issue
  end

  def test_restore_can_explicitly_adopt_a_damaged_backup_with_a_different_marker
    save
    mount
    path = @profile.library_path
    @storage.stop
    another = SecureRandom.hex(16)
    File.write(File.join(path, "library.id"), "Faqieh #{another}")
    File.write(File.join(path, "library.sqlite3"), "damaged catalog")
    mount
    assert_equal "damaged", @storage.issue
    refute_equal another, @profile.get("library_copy")
    prompt = @storage.restore
    assert_equal path, prompt.fetch(:folder)
    assert_equal "damaged catalog", File.read(File.join(path, "library.sqlite3"))
    refute_equal another, @profile.get("library_copy")
    File.write(File.join(path, "library.id"), "Faqieh #{SecureRandom.hex(16)}")
    changed = @storage.restore(confirmation: prompt.fetch(:confirmation))
    refute_equal prompt, changed
    assert_equal "damaged catalog", File.read(File.join(path, "library.sqlite3"))
    File.write(File.join(path, "library.id"), "Faqieh #{another}")
    @storage.restore(confirmation: prompt.fetch(:confirmation))
    assert @storage.library.saved(268454)
    assert_equal another, @profile.get("library_copy")
  end

  def test_restore_still_refuses_a_pending_destination_with_a_damaged_catalog
    destination = interrupt_verified_move
    path = @profile.library_path
    @storage.stop
    File.rename(path, "#{path}.original")
    FileUtils.cp_r(destination, path)
    File.truncate(File.join(path, "library.sqlite3"), 0)
    mount
    assert_equal "damaged", @storage.issue
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.restore }.message
    assert File.zero?(File.join(path, "library.sqlite3"))
  end

  def test_a_remounted_original_can_be_opened_after_marker_loss_during_and_after_a_move
    interrupted = interrupt_verified_move
    2.times do |index|
      path = @profile.library_path
      @storage.stop
      old = "#{path}.original"
      File.rename(path, old)
      FileUtils.cp_r(old, path)
      %w[library.id library.copy].each { |file| FileUtils.rm_f(File.join(path, file)) }
      mount
      assert_equal "library_changed", @storage.issue
      refute @storage.library.mounted?
      @storage.open(path)
      assert @storage.library.saved(268454)
      next unless index.zero?
      destination = File.join(@dir, "another")
      Dir.mkdir(destination)
      @storage.move(destination)
    end
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(interrupted) }.message
  end

  def test_moving_a_repaired_library_takes_its_marker_archives_along
    save
    mount
    path = @profile.library_path
    File.write(File.join(path, "library.id"), "unknown damage")
    @storage.poll
    assert_equal "library_identity", @storage.issue
    @storage.open(path)
    name = File.basename(Dir[File.join(path, "library.id.damaged-*")].fetch(0))
    @storage.move(@dir)
    assert_equal "unknown damage", File.read(File.join(@profile.library_path, name))
    refute File.exist?(File.join(path, name))
    assert_nil @profile.get("move_leftover")
  end

  def test_move_leaves_a_link_named_like_an_archive_with_a_notice
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    path = @profile.library_path
    personal = File.join(@dir, "notes")
    File.write(personal, "keep")
    name = "library.id.damaged-0123456789ab"
    File.symlink(personal, File.join(path, name))
    @storage.move(@dir)
    assert @storage.library.saved(268454)
    assert File.symlink?(File.join(path, name))
    refute File.exist?(File.join(@profile.library_path, name))
    assert_equal "keep", File.read(personal)
    assert_includes @profile.move_paths("move_leftover"), File.realpath(path)
  end

  def test_retry_carries_a_marker_repaired_after_the_final_rename
    target = interrupt_verified_move
    from = @profile.library_path
    File.write(File.join(from, "library.id"), "damage after rename")
    @storage.poll
    @storage.open(from)
    archive = File.basename(Dir[File.join(from, "library.id.damaged-*")].fetch(0))
    interrupt_archive_write
    assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    refute File.exist?(File.join(target, archive))
    assert_equal "damage after rename", File.read(File.join(from, archive))
    @storage.move(@dir)
    assert_equal target, @profile.library_path
    assert_equal "damage after rename", File.read(File.join(target, archive))
    refute File.exist?(File.join(from, archive))
    assert_nil @profile.get("move_leftover")
  end

  def test_a_crash_while_recording_the_archive_identity_leaves_the_completed_move_retryable
    crash_during_archive("")
  end

  def test_a_crash_mid_archive_leaves_the_completed_move_retryable
    crash_during_archive("aft")
  end

  def test_a_remount_after_a_crash_preserves_the_partial_archive_without_blocking_retry
    crash_during_archive("aft", remount: true)
  end

  def test_retry_after_only_the_part_id_changed_keeps_the_unproven_file
    crash_during_archive("aft", remount: :file)
  end

  def test_open_after_a_remount_keeps_the_empty_part_from_interrupted_creation
    crash_during_archive("", remount: :open)
  end

  def test_two_remounted_partial_archives_survive_a_second_interrupted_retry
    crash_during_archive("aft", remount: :twice)
  end

  def test_archive_identity_uses_the_open_file_on_mixed_device_overlay_mounts
    skip "Windows derives the drive from the path" if Gem.win_platform?
    mount
    source = File.join(@dir, "source")
    target = File.join(@dir, "archive")
    File.write(source, "marker")
    directory = @dir
    @storage.define_singleton_method(:identity) do |path|
      device, inode = super(path)
      [path == directory ? device + 1 : device, inode]
    end
    @storage.send(:copy_archive, source, target)
    assert_equal "marker", File.read(target)
    assert_nil @profile.get("move_archive")
    assert_empty Dir[File.join(@dir, ".faqieh-archive-*.part")]
  end

  def crash_during_archive(prefix, remount: false)
    target = interrupt_verified_move
    from = @profile.library_path
    File.write(File.join(from, "library.id"), "after rename")
    @storage.poll
    @storage.open(from)
    source = Dir[File.join(from, "library.id.damaged-*")].fetch(0)
    final = File.join(target, File.basename(source))
    @storage.stop
    @profile.close
    # Exercise the real move so both journals use the same resolved paths
    # even when the temporary directory has a symlinked parent on macOS.
    script = <<~RUBY
      require_relative "lib/faqieh/app"
      directory, prefix = ARGV
      profile = Faqieh::Profile.new(directory)
      storage = Faqieh::Storage.new(profile, nil, active: -> { false })
      profile.define_singleton_method(:set) do |key, value|
        if prefix.empty? && key == "move_archive" && value && JSON.parse(value)[1]
          exit! 0
        end
        super(key, value)
      end
      storage.define_singleton_method(:write_archive) do |_, io|
        io.write(prefix)
        io.fsync
        exit! 0
      end
      storage.move(directory)
      exit! 1
    RUBY
    system(RbConfig.ruby, "-e", script, @dir, prefix, chdir: File.expand_path("..", __dir__), exception: true)
    @profile = Faqieh::Profile.new(@dir)
    refute File.exist?(final)
    part = Dir[File.join(target, ".faqieh-archive-*.part")].fetch(0)
    recorded, identity, original = JSON.parse(@profile.get("move_archive"))
    assert_equal part, recorded
    assert_equal JSON.parse(@profile.get("move_copy")).fetch("from"), File.dirname(original)
    assert_equal prefix.empty?, identity.nil?
    assert_equal prefix, File.read(part)
    if remount == :file
      previous = File.join(@dir, "previous-part")
      File.rename(part, previous)
      FileUtils.cp(previous, part)
      refute_equal identity, @storage.send(:identity, part)
    elsif remount
      File.rename(target, "#{target}.before-remount")
      FileUtils.cp_r("#{target}.before-remount", target)
    end
    if remount == :twice
      @profile.close
      system(RbConfig.ruby, "-e", script, @dir, prefix, chdir: File.expand_path("..", __dir__), exception: true)
      @profile = Faqieh::Profile.new(@dir)
      File.rename(target, "#{target}.second-remount")
      FileUtils.cp_r("#{target}.second-remount", target)
    end
    mount
    if remount
      File.write(part, "keep")
      assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
      assert_equal "keep", File.read(part)
      File.write(part, prefix)
      interrupt_archive_write
      assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    else
      refute File.exist?(part)
      assert_nil @profile.get("move_archive")
    end
    if remount == :open
      @storage.open(target)
    else
      @storage.move(@dir)
    end
    assert_nil @profile.get("move_archive")
    assert_nil @profile.get("move_copy")
    if remount
      parts = Dir[File.join(target, ".faqieh-archive-*.part")]
      assert_equal(remount == :twice ? 2 : 1, parts.length)
      parts.each { |path| assert_equal prefix, File.read(path) }
    end
    assert_equal target, @profile.library_path
    assert_equal "after rename", File.read(final)
  end

  def test_identity_failure_after_exclusive_creation_keeps_the_archive_recoverable
    mount
    source = File.join(@dir, "source")
    File.write(source, "marker")
    @storage.define_singleton_method(:identity) do |path|
      raise Errno::EIO if path.end_with?(".part")
      super(path)
    end
    assert_raises(Errno::EIO) { @storage.send(:copy_archive, source, File.join(@dir, "archive")) }
    part, expected = JSON.parse(@profile.get("move_archive"))
    assert_equal File.stat(part).ino, expected.last
    @storage.stop
    mount
    refute File.exist?(part)
    assert_nil @profile.get("move_archive")
  end

  def test_archive_recovery_leaves_unfamiliar_files_and_replacements_alone
    source = File.join(@dir, "source")
    File.write(source, "previous marker")
    mount
    part = File.join(@dir, ".faqieh-archive-#{SecureRandom.hex(12)}.part")
    File.write(part, "personal")
    marker = JSON.generate([part, @storage.send(:identity, part), source, @storage.send(:identity, @dir)])
    @profile.set("move_archive", JSON.generate([part, nil, source, @storage.send(:identity, @dir)]))
    @storage.send(:recover_archive)
    assert_equal "personal", File.read(part)
    @profile.set("move_archive", marker)
    @storage.send(:recover_archive)
    assert_equal "personal", File.read(part)
    File.rename(part, part + ".saved")
    File.write(part, "prev")
    @storage.send(:recover_archive)
    assert_equal "prev", File.read(part)
    assert_equal "personal", File.read(part + ".saved")
  end

  def test_archive_publication_without_hard_links_preserves_conflicts
    skip "Windows uses MoveFileExW" if Gem.win_platform?
    script = <<~RUBY
      require_relative "lib/faqieh/device"
      def File.link(*) = raise(Errno::ENOTSUP)
      part, target = ARGV
      Faqieh::Device.publish_archive(part, target)
      File.write(part, "keep")
      begin
        Faqieh::Device.publish_archive(part, target)
        abort "conflict ignored"
      rescue Errno::EEXIST
      end
      abort "archive replaced" unless File.read(target) == "marker"
      File.unlink(target)
      Faqieh::Device.define_singleton_method(:system) { |*| false }
      begin
        Faqieh::Device.publish_archive(part, target)
        abort "failure ignored"
      rescue IOError
      end
    RUBY
    part, target = %w[part archive].map { File.join(@dir, it) }
    File.write(part, "marker")
    system(RbConfig.ruby, "-e", script, part, target, chdir: File.expand_path("..", __dir__), exception: true)
    assert_equal "keep", File.read(part)
  end

  def test_a_conflicting_archive_appearing_during_publication_is_never_replaced
    mount
    source, target = %w[original existing].map { File.join(@dir, it) }
    File.write(source, "archive")
    @storage.define_singleton_method(:write_archive) do |file, out|
      super(file, out)
      File.write(target, "keep")
    end
    assert_raises(Errno::EEXIST) { @storage.send(:copy_archive, source, target) }
    assert_equal "keep", File.read(target)
    assert_equal "archive", File.read(source)
    assert_empty Dir[File.join(@dir, ".faqieh-archive-*.part")]
  end

  def test_move_keeps_personal_links_in_media_but_blocks_a_linked_recording
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    path = @profile.library_path
    personal = File.join(@dir, "personal")
    File.write(personal, "keep")
    link = File.join(path, "media", "notes")
    File.symlink(personal, link)
    recording = @storage.library.audio(@storage.library.item(268454))
    File.rename(recording, recording + ".save")
    File.symlink(personal, recording)
    assert_equal "library_link", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
    File.unlink(recording)
    File.rename(recording + ".save", recording)
    @storage.move(@dir)
    assert File.symlink?(link)
    refute File.symlink?(File.join(@profile.library_path, "media", "notes"))
    assert_equal "keep", File.read(personal)
    assert_includes @profile.move_paths("move_leftover"), File.realpath(path)
    assert File.file?(@storage.library.audio(@storage.library.item(268454)))
  end

  def interrupt_archive_write
    @storage.define_singleton_method(:write_archive) do |source, out|
      unless @interrupted_archive
        @interrupted_archive = true
        out.write(File.binread(source, 3))
        raise Errno::ENOSPC
      end
      super(source, out)
    end
  end

  def test_failed_archive_of_an_unfamiliar_marker_keeps_only_the_original_bytes
    mount
    staging = File.join(@dir, "copy.part")
    Dir.mkdir(staging)
    marker = File.join(staging, "library.id")
    File.write(marker, "unrecognized")
    from = @profile.library_path
    args = [staging, @storage.send(:identity, staging), "library.id", SecureRandom.hex(16), from]
    interrupt_archive_write
    assert_raises(Errno::ENOSPC) { @storage.send(:clean_staged_marker, *args) }
    assert_empty Dir[File.join(from, "library.id.damaged-*")]
    assert_equal "unrecognized", File.read(marker)
    assert @storage.send(:clean_staged_marker, *args)
    backup = Dir[File.join(from, "library.id.damaged-*")].fetch(0)
    assert_equal "unrecognized", File.read(backup)
    assert_raises(Errno::EEXIST) { @storage.send(:copy_archive, backup, backup) }
    assert_equal "unrecognized", File.read(backup)
  end

  def test_retry_reclaims_staging_space_despite_unrelated_links_in_the_active_library
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    from = @profile.library_path
    personal = File.join(@dir, "notes")
    File.write(personal, "keep")
    links = %w[notes library.source.damaged-0123456789ab].map { File.join(from, it) }
    links.each { File.symlink(personal, it) }
    @storage.define_singleton_method(:discard_copy) { |*| false }
    @storage.define_singleton_method(:copy_files) do |source, target|
      super(source, target)
      raise Errno::ENOSPC
    end
    assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    staging = JSON.parse(@profile.get("move_copy")).fetch("staging")
    @storage.stop
    mount
    @storage.move(@dir)
    refute File.exist?(staging)
    assert_nil @profile.get("move_partial")
    assert @storage.library.saved(268454)
    assert links.all? { File.symlink?(it) }
    assert_equal "keep", File.read(personal)
    assert_includes @profile.move_paths("move_leftover"), File.realpath(from)
  end

  def test_an_explicit_open_preserves_unknown_marker_bytes_after_a_remount
    save
    mount
    @storage.stop
    path = @profile.library_path
    File.rename(path, "#{path}.before")
    FileUtils.cp_r("#{path}.before", path)
    File.write(File.join(path, "library.id"), "unknown damage")
    mount
    assert_equal "library_identity", @storage.issue
    @storage.open(path)
    assert @storage.library.saved(268454)
    assert_equal "unknown damage", File.read(Dir[File.join(path, "library.id.damaged-*")].fetch(0))
  end

  def test_a_stale_source_receipt_is_preserved_and_replaced_before_moving
    save
    mount
    from = @profile.library_path
    stale = "Faqieh #{SecureRandom.hex(16)}"
    File.write(File.join(from, "library.source"), stale)
    @storage.move(@dir)
    refute File.exist?(File.join(from, "library.source"))
    assert_equal stale, File.read(Dir[File.join(@profile.library_path, "library.source.damaged-*")].fetch(0))
    assert_nil @profile.get("move_leftover")
  end

  def test_restore_confirms_the_recovery_database_when_the_catalog_and_identity_are_lost
    save
    mount
    path = @profile.library_path
    @storage.stop
    File.unlink(File.join(path, "library.id"))
    File.truncate(File.join(path, "library.sqlite3"), 0)
    mount
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert @storage.library.saved(268454)
    assert_equal @profile.get("library_copy"), @storage.send(:copy_identity, path)
    @storage.stop
    mount
    assert_nil @storage.issue
  end

  %w[library.id library.copy].each do |name|
    [nil, "\0" * 39, "unrecognized", "unexpected" * 512].each_with_index do |contents, index|
      next if !contents && name == "library.copy"
      define_method("test_retry_after_interrupted_#{name.tr('.', '_')}_creation_#{index}") do
        save
        mount
        @storage.define_singleton_method(:discard_copy) { |*| false }
        @storage.define_singleton_method(:mark_copy) do |path, token, file = "library.copy"|
          if file == name
            File.binwrite(File.join(path, file), contents) if contents
            raise Errno::ENOSPC
          end
          super(path, token, file)
        end
        assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
        partial = JSON.parse(@profile.get("move_copy")).fetch("staging")
        @storage.stop
        mount
        @storage.move(@dir)
        refute File.exist?(partial)
        assert_nil @profile.get("move_partial")
        assert_nil @profile.get("move_leftover")
        assert @storage.library.saved(268454)
        if contents
          archive = Dir[File.join(@profile.library_path, "#{name}.damaged-*")].fetch(0)
          assert_equal contents, File.binread(archive)
        end
      end
    end

    define_method("test_retry_cleans_up_a_torn_#{name.tr('.', '_')}_write") do
      save
      mount
      @storage.define_singleton_method(:discard_copy) { |*| false }
      @storage.define_singleton_method(:mark_copy) do |path, token, file = "library.copy"|
        if file == name
          File.write(File.join(path, file), "Faqieh #{token[0, 5]}")
          raise Errno::ENOSPC
        end
        super(path, token, file)
      end
      assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
      partial = JSON.parse(@profile.get("move_copy")).fetch("staging")
      @storage.stop
      mount
      @storage.move(@dir)
      refute File.exist?(partial)
      assert_nil @profile.get("move_partial")
      assert @storage.library.saved(268454)
    end
  end

  def test_retry_preserves_the_whole_staging_folder_when_its_receipt_conflicts
    save
    mount
    from = @profile.library_path
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    token = SecureRandom.hex(16)
    @storage.send(:mark_copy, staging, token, "library.id")
    @storage.send(:copy_files, from, staging)
    @storage.send(:mark_copy, staging, SecureRandom.hex(16))
    @profile.set("move_copy", JSON.generate(from:, target:, staging:, token:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging)))
    @storage.stop
    mount
    files = -> { Dir.glob("#{staging}/**/*").select { File.file?(it) }.to_h { [it, File.binread(it)] } }
    before = files.call
    @storage.move(@dir)
    assert @storage.library.saved(268454)
    assert_equal before, files.call
    assert_includes @profile.move_paths("move_partial"), staging
  end

  def test_opening_an_interrupted_destination_without_the_source_still_needs_a_receipt
    target = interrupt_verified_move
    source = @profile.library_path
    @storage.stop
    File.rename(source, "#{source}.offline")
    marker = File.join(target, "library.copy")
    File.rename(marker, "#{target}.receipt")
    mount
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.open(target) }.message
    File.rename("#{target}.receipt", marker)
    @storage.open(target)
    assert @storage.library.saved(268454)
    assert_nil @profile.get("move_copy")
  end

  def test_copy_interrupted_before_verification_is_blocked_after_rename_over_current_folder
    save
    mount
    @storage.define_singleton_method(:discard_copy) { |*| false }
    @storage.define_singleton_method(:copy_files) do |from, to|
      super(from, to)
      raise Errno::ENOSPC
    end
    assert_raises(Errno::ENOSPC) { @storage.move(@dir) }
    partial = JSON.parse(@profile.get("move_copy")).fetch("staging")
    @storage.stop
    mount
    other = File.join(@dir, "verified")
    Dir.mkdir(other)
    @storage.move(other)
    current = @profile.library_path
    @storage.stop
    File.rename(current, "#{current}.original")
    File.rename(partial, current)
    mount
    assert_equal "move_incomplete", @storage.issue
    refute @storage.library.mounted?
  end

  def test_losing_the_verification_marker_cannot_exchange_retired_and_active_copies
    retired = interrupt_verified_move
    other = File.join(@dir, "verified")
    Dir.mkdir(other)
    @storage.move(other)
    current = @profile.library_path
    @library = @storage.library
    save(media(2))
    @storage.stop
    [retired, current].each { File.unlink(File.join(it, "library.copy")) }
    File.rename(current, "#{current}.original")
    FileUtils.cp_r(retired, current)
    mount
    assert_equal "move_incomplete", @storage.issue
    assert_raises(Faqieh::Storage::Blocked) { @storage.open(current) }
    File.rename(current, "#{current}.wrong")
    File.rename("#{current}.original", current)
    @storage.poll
    assert_nil @storage.issue
    assert @storage.library.saved(2)
  end

  def test_reused_folder_numbers_do_not_block_opening_a_renamed_original_library
    save
    mount
    original = @profile.library_path
    uuid = @profile.get("library_id")
    @storage.create(@dir)
    renamed = "#{original}.renamed"
    File.rename(original, renamed)
    @profile.set("move_retired", JSON.generate([[@storage.send(:identity, renamed), uuid]]))
    @storage.open(renamed)
    assert @storage.library.saved(268454)
  end

  def test_the_windows_installation_cannot_become_a_library_destination
    save
    mount
    root = File.join(@dir, "Programs", "Faqieh")
    nested = File.join(root, "app", "data")
    Faqieh::Library.new(nested).close
    @storage.define_singleton_method(:installation_folder) { root }
    [root, nested].each do |path|
      %i[open create move].each do |action|
        error = assert_raises(Faqieh::Storage::Blocked) { @storage.public_send(action, path) }
        assert_equal "installation_folder", error.message
      end
      refute File.exist?(File.join(path, "Faqieh Library"))
    end
    assert @storage.library.saved(268454)
    sibling = "#{root} Documents"
    Dir.mkdir(sibling)
    @storage.move(sibling)
    assert @storage.library.saved(268454)
  end

  def library_in_installation
    save
    mount
    root = File.join(@dir, "Programs", "Faqieh")
    FileUtils.mkdir_p(root)
    @storage.move(root)
    root
  end

  def test_moving_an_old_library_out_of_the_installation_leaves_no_empty_folder_blocking_updates
    root = library_in_installation
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    assert_empty Dir.children(root)
    assert_nil @profile.get("move_leftover")
    assert @storage.library.saved(268454)
  end

  def test_moving_a_nested_library_out_removes_only_empty_wrappers
    save
    mount
    root = File.join(@dir, "Programs", "Faqieh")
    nested = File.join(root, "legacy", "downloads")
    FileUtils.mkdir_p(nested)
    @storage.move(nested)
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    assert_empty Dir.children(root)
    assert_nil @profile.get("move_leftover")
    assert @storage.library.saved(268454)
  end

  def test_moving_out_never_removes_or_reports_nested_installer_folders
    save
    mount
    root = File.join(@dir, "Programs", "Faqieh")
    nested = File.join(root, "app", "public")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "desktop.css"), "keep")
    @storage.move(nested)
    previous = @profile.library_path
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    refute File.exist?(previous)
    assert_equal ["desktop.css"], Dir.children(nested)
    assert_equal "keep", File.read(File.join(nested, "desktop.css"))
    assert_nil @profile.get("move_leftover")
    assert @storage.library.saved(268454)
  end

  def test_moving_a_nested_library_out_reports_a_wrapper_with_personal_files
    save
    mount
    root = File.join(@dir, "Programs", "Faqieh")
    nested = File.join(root, "legacy")
    FileUtils.mkdir_p(nested)
    @storage.move(nested)
    File.write(File.join(nested, "notes"), "keep")
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    assert_equal ["notes"], Dir.children(nested)
    assert_equal File.realpath(nested), @profile.get("move_leftover")
  end

  def test_moving_out_of_the_installation_preserves_unrelated_files_and_reports_the_folder
    root = library_in_installation
    previous = @profile.library_path
    extra = File.join(previous, "notes.txt")
    File.write(extra, "keep")
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    assert_equal "keep", File.read(extra)
    assert_equal previous, @profile.get("move_leftover")
    assert @storage.library.saved(268454)
  end

  def test_moving_out_of_the_installation_preserves_a_nonempty_lock
    root = library_in_installation
    previous = @profile.library_path
    lock = File.join(previous, "library.lock")
    @storage.stop
    File.write(lock, "keep")
    mount
    @storage.define_singleton_method(:installation_folder) { root }
    @storage.move(@dir)
    assert_equal "keep", File.read(lock)
    assert_equal previous, @profile.get("move_leftover")
    assert @storage.library.saved(268454)
  end

  def test_a_changed_destination_marker_blocks_activation_and_cleanup_even_with_the_same_folder_id
    save
    mount
    source = @profile.library_path
    target = File.join(File.realpath(@dir), "Faqieh Library")
    @storage.define_singleton_method(:sync_directory) do |path|
      super(path)
      if path == File.dirname(target) && File.directory?(target)
        File.binwrite(File.join(target, "library.copy"), "different drive")
      end
    end
    assert_equal "move_changed", assert_raises(Faqieh::Storage::Blocked) { @storage.move(@dir) }.message
    assert_equal source, @profile.library_path
    assert @storage.library.saved(268454)
    assert_equal "different drive", File.binread(File.join(target, "library.copy"))
    assert File.file?(File.join(target, "library.sqlite3"))
  end

  def test_interruption_either_side_of_mkdir_only_leaves_a_notice_for_a_real_orphan
    parent = File.realpath(@dir)
    staging = File.join(parent, "Faqieh Library.123.part")
    intent = JSON.generate([staging, File.stat(parent).then { [it.dev, it.ino] }])
    @profile.set("move_mkdir", intent)
    mount
    assert_nil @profile.get("move_mkdir")
    assert_nil @profile.get("move_partial")
    @storage.stop
    @profile.set("move_mkdir", intent)
    Dir.mkdir(staging)
    mount
    assert_nil @profile.get("move_mkdir")
    assert_equal staging, @profile.get("move_partial")
    assert Dir.exist?(staging)
  end

  def test_a_long_move_allows_reads_and_recovers_after_a_failed_copy
    save
    mount
    original = @profile.library_path
    target = File.join(@dir, "target")
    Dir.mkdir(target)
    started, finish = Queue.new, Queue.new
    @storage.define_singleton_method(:copy_files) do |*|
      started << true
      finish.pop
      raise Errno::ENOSPC
    end
    move = Thread.new do
      @storage.move(target)
    rescue Errno::ENOSPC
      :full
    end
    Timeout.timeout(3) do
      started.pop
      @storage.use do
        assert @storage.moving?
        assert_equal "abcdefgh", File.read(@storage.library.audio(@storage.library.saved(268454)))
        assert_raises(ArgumentError) { @storage.open(target) }
      end
    end
    finish.close
    assert_equal :full, move.value
    assert_nil @profile.get("move_copy")
    refute @storage.moving?
    assert_equal original, @profile.library_path
    assert @storage.library.any?
    refute File.exist?(File.join(target, "Faqieh Library"))
  ensure
    finish&.close
    move&.join
  end

  def test_failed_move_leaves_a_replacement_drive_untouched
    save
    mount
    target = File.join(@dir, "target")
    Dir.mkdir(target)
    @storage.define_singleton_method(:copy_files) do |_, staging|
      File.rename(staging, "#{staging}.disconnected")
      Dir.mkdir(staging)
      File.write(File.join(staging, "other"), "unrelated")
      raise Errno::EIO
    end
    assert_raises(Errno::EIO) { @storage.move(target) }
    refute_nil @profile.get("move_copy")
    assert_equal "unrelated", File.read(Dir.glob(File.join(target, "*.part", "other")).fetch(0))
    assert @storage.library.any?
  end

  def test_failed_move_activation_retains_the_source_and_allows_retry
    save
    mount
    original = @profile.library_path
    target = File.join(@dir, "target")
    Dir.mkdir(target)
    activation = File.join(target, "Faqieh Library", "library.sqlite3")
    failed = false
    @profile.define_singleton_method(:transaction) do |&change|
      if !failed && File.file?(activation)
        failed = true
        raise Errno::ENOSPC
      end
      super(&change)
    end
    assert_raises(Errno::ENOSPC) { @storage.move(target) }
    assert failed
    assert_nil @profile.get("move_copy")
    assert_equal original, @profile.library_path
    assert @storage.library.any?
    refute File.exist?(File.join(target, "Faqieh Library"))
    @storage.move(target)
    assert_equal "abcdefgh", File.read(@storage.library.audio(@storage.library.saved(268454)))
  end

  def test_switching_libraries_cancels_a_stalled_transfer_without_losing_it
    started, stalled = Queue.new, Queue.new
    source = Object.new
    record = media(1)
    source.define_singleton_method(:manifest) { |*| record }
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response["Content-Type"] = "audio/webm"
    response["Content-Length"] = "8"
    response["ETag"] = '"file"'
    response.define_singleton_method(:read_body) do |&block|
      block.call("abc")
      started << true
      stalled.pop
    end
    source.define_singleton_method(:request) { |*, &block| block.call(response) }
    @library.enqueue(record)
    @library.close
    external = File.join(@dir, "external")
    Faqieh::Library.new(external).close
    @storage = Faqieh::Storage.new(@profile, source, active: -> { true })
    Timeout.timeout(15) { started.pop }
    Timeout.timeout(10) { @storage.open(external) }
    assert_equal File.realpath(external), @storage.library.directory
    assert_equal "abc", File.read(@library.partial(1))
  ensure
    stalled&.close
  end

  def test_bad_selection_does_not_replace_a_healthy_library
    save
    mount
    path = File.join(@dir, "other")
    Dir.mkdir(path)
    File.write(File.join(path, "library.sqlite3"), "not a database")
    assert_raises(SQLite3::Exception) { @storage.open(path) }
    assert_nil @storage.issue
    assert @storage.library.saved(268454)
  end

  def test_renaming_an_interrupted_copy_does_not_make_it_a_library
    save
    mount
    staging = File.join(@dir, "stage")
    Dir.mkdir(staging)
    @storage.send(:copy_files, @profile.library_path, staging)
    @profile.set("move_copy", JSON.generate(from: @profile.library_path, target: File.join(@dir, "other"),
      identity: @storage.send(:identity, staging), staging:))
    renamed = File.join(@dir, "formerly-partial")
    File.rename(staging, renamed)
    @storage.stop
    mount
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(renamed) }.message
    @storage.move(@dir)
    @storage.stop
    mount
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(renamed) }.message
  end

  def test_a_new_library_can_reuse_the_path_and_inode_of_a_retired_copy
    save
    mount
    path = File.join(@dir, "other")
    Faqieh::Library.new(path).close
    uuid = @profile.get("library_id")
    @profile.set("move_partial", path)
    @profile.set("move_retired", JSON.generate([[@storage.send(:identity, path), uuid]]))
    @storage.open(path)
    refute_equal uuid, @profile.get("library_id")
    assert_nil @profile.get("move_partial")
  end

  def test_a_retired_copy_stays_blocked_after_its_volume_is_remounted
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    Dir.mkdir(target)
    @storage.send(:copy_files, from, target)
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, target), staging: "#{target}.123.part"))
    @storage.stop
    mount
    @storage.library.set("example", "new")
    elsewhere = File.join(@dir, "elsewhere")
    Dir.mkdir(elsewhere)
    @storage.move(elsewhere)
    File.rename(target, "#{target}.detached")
    FileUtils.cp_r("#{target}.detached", target)
    @storage.stop
    mount
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(target) }.message
    assert_equal "new", @storage.library.get("example")
    File.rename(target, "#{target}.stale")
    Faqieh::Library.new(target).close
    @storage.open(target)
    refute @storage.library.saved(268454)
  end

  def test_a_verified_move_can_reuse_a_retired_directory_identity
    save
    mount
    uuid = @profile.get("library_id")
    @storage.define_singleton_method(:copy_files) do |from, staging|
      @profile.set("move_retired", JSON.generate([[identity(staging), uuid]]))
      super(from, staging)
    end
    @storage.move(@dir)
    moved = @profile.library_path
    other = File.join(@dir, "other")
    Faqieh::Library.new(other).close
    @storage.open(other)
    @storage.open(moved)
    assert @storage.library.saved(268454)
  end

  def test_a_legacy_retired_path_survives_a_change_of_volume_identity
    save
    mount
    stale = File.join(File.realpath(@dir), "old")
    @storage.stop
    FileUtils.cp_r(@profile.library_path, stale)
    mount
    @profile.set("move_partial", stale)
    @profile.set("move_retired", JSON.generate([[[0, 0], @profile.get("library_id")]]))
    partial = File.join(@dir, "partial")
    Dir.mkdir(partial)
    @storage.send(:retire_copy, {"staging" => partial, "target" => "#{partial}.target", "identity" => [1, 2],
      "id" => @profile.get("library_id")})
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(stale) }.message
    FileUtils.cp(File.join(stale, "library.id"), File.join(stale, "library.copy"))
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(stale) }.message
  end

  def test_retiring_an_unplugged_copy_preserves_both_the_notice_and_a_legacy_path_only_guard
    save
    mount
    from = File.realpath(@profile.library_path)
    old = File.join(@dir, "old")
    Dir.mkdir(old)
    @storage.send(:copy_files, from, old)
    @storage.stop
    mount
    @profile.set("move_partial", old)
    drive = File.join(@dir, "drive")
    target = File.join(drive, "Faqieh Library")
    staging = "#{target}.123.part"
    FileUtils.mkdir_p(staging)
    File.write(File.join(staging, "media"), "keep")
    @profile.set("move_copy", JSON.generate(from:, target:, staging:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging)))
    File.rename(drive, "#{drive}.absent")
    @storage.move(@dir)
    File.rename("#{drive}.absent", drive)
    @storage.stop
    mount
    page = Faqieh::View.new(@storage.library, @profile, false).render("/downloads", {})
    assert_includes page, staging
    assert_equal "keep", File.read(File.join(staging, "media"))
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(old) }.message
  end

  def test_an_unplugged_completed_copy_is_named_after_the_drive_returns
    save
    mount
    from = File.realpath(@profile.library_path)
    drive = File.join(File.realpath(@dir), "drive")
    target = File.join(drive, "Faqieh Library")
    FileUtils.mkdir_p(target)
    @storage.send(:copy_files, from, target)
    @profile.set("move_copy", JSON.generate(from:, target:, staging: "#{target}.123.part",
      id: @profile.get("library_id"), identity: @storage.send(:identity, target)))
    @storage.stop
    File.rename(drive, "#{drive}.absent")
    mount
    @storage.move(@dir)
    page = -> { Faqieh::View.new(@storage.library, @profile, false).render("/downloads", {}) }
    refute_includes page.call, target
    File.rename("#{drive}.absent", drive)
    @storage.stop
    mount
    assert_includes page.call, target
    assert_equal "move_incomplete", assert_raises(Faqieh::Storage::Blocked) { @storage.open(target) }.message
  end

  def test_cleanup_does_not_prune_directories_through_a_staging_symlink
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    other = File.join(@dir, "other")
    empty = File.join(other, "keep", "empty")
    FileUtils.mkdir_p(empty)
    File.symlink(other, File.join(staging, "media"))
    @profile.set("move_copy", JSON.generate(from:, target:, staging:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging)))
    @storage.move(@dir)
    assert File.directory?(empty)
    assert_equal staging, @profile.get("move_partial")
    assert @storage.library.saved(268454)
  end

  def test_an_unsafe_staging_lock_is_left_alone_and_a_new_move_can_finish
    skip "Windows symlinks require Developer Mode" if Gem.win_platform?
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    lock = File.join(staging, "library.lock")
    File.symlink(File.join(from, "library.lock"), lock)
    @profile.set("move_copy", JSON.generate(from:, target:, staging:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging)))
    @storage.move(@dir)
    assert File.symlink?(lock)
    assert_equal staging, @profile.get("move_partial")
    assert @storage.library.saved(268454)
  end

  def test_retry_keeps_remounted_partial_copies_and_previous_cleanup_notices
    save
    mount
    earlier = File.realpath(@profile.library_path)
    @storage.define_singleton_method(:clear_source) { |*| raise Errno::EACCES }
    partials = []
    2.times do |i|
      parent = File.join(File.realpath(@dir), i.to_s)
      Dir.mkdir(parent)
      target = File.join(parent, "Faqieh Library")
      staging = "#{target}.123.part"
      Dir.mkdir(staging)
      File.write(File.join(staging, "keep"), "remounted")
      @profile.set("move_copy", JSON.generate(from: @profile.library_path, target:, id: @profile.get("library_id"),
        identity: [0, 0], staging:))
      @storage.move(parent)
      assert_equal "remounted", File.read(File.join(staging, "keep"))
      partials << staging
    end
    page = Faqieh::View.new(@storage.library, @profile, false).render("/downloads", {})
    (partials + [earlier, File.join(File.realpath(@dir), "0", "Faqieh Library")]).each do |path|
      assert_includes page, ">#{path}</bdi>"
    end
  end

  def test_retry_reclaims_an_empty_staging_lock_after_validation
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    @storage.send(:copy_files, from, staging)
    @storage.send(:lock_library, staging).close
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging), staging:))
    @storage.stop
    mount
    # On Windows the CRT descriptor's device number can differ from the
    # drive number returned by a stat of the same path.
    @storage.define_singleton_method(:lock_library) do |path|
      lease = super(path)
      if path == staging
        lease.define_singleton_method(:stat) do
          result = super()
          device = result.dev + 1
          result.define_singleton_method(:dev) { device }
          result
        end
      end
      lease
    end
    @storage.move(@dir)
    refute File.exist?(staging)
    assert_nil @profile.get("move_partial")
    assert @storage.library.saved(268454)
  end

  def test_staging_cleanup_preserves_nonempty_lock_files
    mount
    staging = File.join(@dir, "stage")
    Dir.mkdir(staging)
    lock = File.join(staging, "library.lock")
    File.write(lock, "keep")
    refute @storage.send(:clean_staging, staging, @profile.library_path, @storage.send(:identity, staging))
    assert_equal "keep", File.read(lock)
  end

  def test_restore_before_registration_can_roll_back_an_interrupted_backup
    save
    @library.set("example", "original")
    @library.close
    backup = File.join(@profile.library_path, "recovery.sqlite3")
    script = <<~RUBY
      require "sqlite3"
      db = SQLite3::Database.new(ARGV.fetch(0))
      db.execute("PRAGMA cache_size=3")
      db.execute("BEGIN IMMEDIATE")
      db.execute("UPDATE copy_settings SET value=zeroblob(512000) WHERE key='example'")
      exit! 0
    RUBY
    system(RbConfig.ruby, "-e", script, backup, exception: true)
    assert File.exist?("#{backup}-journal")
    File.write(File.join(@profile.library_path, "library.sqlite3"), "broken")
    mount
    assert_nil @profile.get("library_id")
    assert_equal "damaged", @storage.issue
    @storage.restore
    assert_equal "original", @storage.library.get("example")
    assert @storage.library.saved(268454)
  end

  def test_retry_removes_only_verified_media_when_the_staging_catalog_is_stale
    save
    mount
    from = File.realpath(@profile.library_path)
    target = File.join(File.realpath(@dir), "Faqieh Library")
    staging = "#{target}.123.part"
    Dir.mkdir(staging)
    @storage.send(:copy_files, from, staging)
    @profile.set("move_copy", JSON.generate(from:, target:, id: @profile.get("library_id"),
      identity: @storage.send(:identity, staging), staging:))
    catalog = File.join(staging, "library.sqlite3")
    before = Digest::SHA256.file(catalog).hexdigest
    @storage.stop
    mount
    @storage.library.set("example", "new")
    @storage.move(@dir)
    assert_equal "new", @storage.library.get("example")
    refute File.exist?(File.join(staging, "media"))
    refute File.exist?(catalog)
    assert_equal before, Digest::SHA256.file(Dir["#{catalog}.*"].fetch(0)).hexdigest
    assert_equal staging, @profile.get("move_partial")
  end

  def test_pending_arabic_backfill_does_not_prevent_old_library_cleanup
    save
    mount
    @storage.downloads.stop
    from = @profile.library_path
    @storage.library.run("UPDATE arabic_index SET through=0")
    @storage.move(@dir)
    assert_nil @profile.get("move_leftover")
    refute File.exist?(File.join(from, "library.sqlite3"))
    assert @storage.library.saved(268454)
    Timeout.timeout(5) { sleep 0.01 until @storage.library.arabic_index? }
  end

  %w[corrupt empty missing].each do |state|
    define_method("test_restore_#{state}_catalog_with_a_valid_backup_before_the_first_profile_registration") do
      save
      @library.close
      catalog = File.join(@profile.library_path, "library.sqlite3")
      case state
      when "corrupt" then File.write(catalog, "corrupt")
      when "empty" then File.truncate(catalog, 0)
      when "missing" then File.delete(catalog)
      end
      assert_nil @profile.get("library_id")
      mount
      assert_equal "damaged", @storage.issue
      @storage.restore
      assert_nil @storage.issue
      assert @storage.library.saved(268454)
    end
  end

  def test_legacy_restore_retries_a_failed_revision_write_without_discarding_the_row
    save
    id = 268454
    @library.index(id, "en", [segment(2, "original")], "r1")
    path = @library.transcript(id, "en")
    File.rename(path, @library.transcript(id, "en", nil))
    @library.run("DELETE FROM settings WHERE key='versioned_text'")
    uuid = @library.get("uuid")
    @library.close
    Faqieh::Recovery.restore(@profile.library_path, uuid)
    Dir.mkdir("#{path}.part")
    @library = Faqieh::Library.new(@profile.library_path)
    @library.rebuild_batch
    assert_equal "r1", @library.transcript_revision(id, "en")
    Dir.rmdir("#{path}.part")
    @library.close
    @library = Faqieh::Library.new(@profile.library_path)
    @library.rebuild_batch
    assert_equal [2], @library.search("original").map { it["start"] }
    assert File.file?(path)
  end

  def test_legacy_library_upgrades_recovery_files_from_committed_passages
    save
    id = 268454
    @library.index(id, "en", [segment(2, "original")], "r1")
    versioned = @library.transcript(id, "en")
    old = @library.transcript(id, "en", nil)
    File.unlink(versioned)
    File.write(old, JSON.generate([segment(81, "uncommitted")]))
    @library.run("DELETE FROM settings WHERE key='versioned_text'")
    mount
    assert_equal "original", JSON.parse(File.read(versioned)).first["content"]
    refute File.exist?(old)
    assert_equal "1", @storage.library.get("versioned_text")
  end

  def test_restore_accepts_a_legacy_backup_before_its_first_upgrade
    save
    id = 268454
    @library.index(id, "en", [segment(2, "original")], "r1")
    File.rename(@library.transcript(id, "en"), @library.transcript(id, "en", nil))
    @library.run("DELETE FROM settings WHERE key='versioned_text'")
    uuid = @library.get("uuid")
    @library.close
    Faqieh::Recovery.restore(@profile.library_path, uuid)
    @library = Faqieh::Library.new(@profile.library_path)
    @library.rebuild_batch
    assert_equal "r1", @library.transcript_revision(id, "en")
    assert_equal [2], @library.search("original").map { it["start"] }
  end

  def test_interruption_after_writing_a_correction_keeps_the_committed_text
    save
    id = 268454
    @library.index(id, "en", [segment(2, "original")], "r1")
    uuid = @library.get("uuid")
    @library.define_singleton_method(:transaction) do |&write|
      super() { write.call; raise IOError }
    end
    assert_raises(IOError) { @library.index(id, "en", [segment(81, "correction")], "r2") }
    @library.close
    Faqieh::Recovery.restore(@profile.library_path, uuid)
    @library = Faqieh::Library.new(@profile.library_path)
    @library.rebuild_batch
    assert_equal "r1", @library.transcript_revision(id, "en")
    assert_equal [2], @library.search("original").map { it["start"] }
    assert_empty @library.search("correction")
  end

  def test_damaged_transcript_cannot_block_other_languages
    save
    @library.index(268454, "ar", [segment(0, "العلم")], "a")
    @library.index(268454, "en", [segment(30, "Knowledge")], "e")
    @library.run("INSERT INTO rebuild SELECT media_id,language FROM transcripts")
    File.write(@library.transcript(268454, "ar"), "[null]")
    @library.rebuild_batch
    assert_equal [30], @library.search("Knowledge").map { it["start"] }
    assert_equal 1, @library.saved(268454)["transcript_failed"]
    refute @library.rebuild_batch
  end

  def test_one_unreadable_file_does_not_starve_the_rebuild_or_queue
    save
    @library.index(268454, "ar", [segment(0, "العلم")], "a")
    @library.index(268454, "en", [segment(30, "Knowledge")], "e")
    @library.run("INSERT INTO rebuild SELECT media_id,language FROM transcripts")
    File.unlink(@library.transcript(268454, "ar"))
    Dir.mkdir(@library.transcript(268454, "ar"))
    assert @library.rebuild_batch
    assert_empty @library.search("العلم")
    assert_equal [30], @library.search("Knowledge").map { it["start"] }
    assert_equal 1, @library.saved(268454)["transcript_failed"]
    refute @library.rebuild_batch
  end

  def test_restore_200_completions_after_catalog_damage
    rows = (1..200).map { media(it).merge("position"=>it * 2, "channels"=>[{"id"=>3,"name"=>"Podcast"}]) }
    @library.store_playlist({"id"=>7,"title"=>"Trip","media"=>rows}, confirm: true)
    rows.each do |record|
      save(record)
      @library.index(record["id"], "en", [segment(56,"Trip #{record["id"]}")], "v1")
    end
    assert_raises(RuntimeError) { @library.transaction { @library.run("DELETE FROM media"); raise "interrupted" } }
    files = Dir.glob(File.join(@library.directory,"media","**","*.*"))
    hashes = files.map { Digest::SHA256.file(it).hexdigest }
    id = @library.get("uuid")
    @profile.set("library_id", id)
    @library.close
    File.write(File.join(@library.directory, "library.sqlite3"), "damaged")
    mount
    assert_equal "damaged", @storage.issue
    @storage.restore
    recovered = @storage.library
    assert_equal 200, recovered.collection("channels").first["saved"]
    assert_equal 400, recovered.collection("playlists", 7, offset: 199).first["position"]
    assert_equal "Reading <200>", recovered.saved(200)["title"]
    deadline = Time.now + 12
    sleep 0.02 until recovered.rebuild_progress[:done] == 200 || Time.now > deadline
    assert_equal [56], recovered.search("Trip 200").map { it["start"] }
    assert_equal hashes, files.map { Digest::SHA256.file(it).hexdigest }
  end
end
