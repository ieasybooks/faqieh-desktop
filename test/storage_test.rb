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

  def test_disconnection_never_creates_a_replacement_at_the_same_path
    save
    mount
    folder = @profile.library_path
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
    @storage.move(external)
    moved = @profile.library_path
    assert_equal File.join(File.realpath(external), "Faqieh Library"), moved
    refute File.exist?(@library.audio(@storage.library.saved(268454)))
    assert_equal "abc", File.read(@storage.library.partial(10))
    assert_equal "abcdefgh", File.read(@storage.library.audio(@storage.library.saved(268454)))
    assert_nil @storage.library.get("private")
    fresh = Faqieh::Profile.new(File.join(@dir,"fresh"))
    portable = Faqieh::Storage.new(fresh, nil, active: -> { false })
    portable.open(moved)
    assert_equal "المكتبة", portable.library.search("المكتبة").first["body"]
  ensure
    portable&.stop
    fresh&.close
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
    Timeout.timeout(3) do
      started.pop
      @storage.open(external)
    end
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
