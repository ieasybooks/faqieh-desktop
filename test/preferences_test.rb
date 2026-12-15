require_relative "test_helper"

class PreferencesTest < DesktopTest
  def test_the_settings_and_header_switch_both_show_the_current_mode
    %w[ar en].each do |language|
      @profile.set("language", language)
      @profile.set("library", "Music/One & <Two>")
      view = Faqieh::View.new(@library, @profile, false)
      @profile.set("offline", "1")
      settings = view.render("/settings", {})
      assert_includes settings, "Music/One &amp; &lt;Two&gt;"
      assert_includes settings, 'role="switch" data-manual checked'
      assert_match(/<button[^>]*data-move\b/, settings)
      assert_includes view.render("/chrome", {}), 'role="switch" data-manual checked'
      @profile.set("offline", "0")
      refute_includes view.render("/chrome", {}), 'data-manual checked'
      refute_includes view.render("/settings", {}), 'data-manual checked'
    end
  end

  def test_read_only_and_recovery_keep_open_available_and_block_moves
    @library.define_singleton_method(:read_only?) { true }
    damaged = Faqieh::View.new(@library, @profile, false, issue: "damaged")
    %w[settings downloads].each do |path|
      page = damaged.render("/#{path}", {})
      assert_includes page, 'data-restore'
      assert_includes page, 'data-existing'
      refute_match(/<button[^>]*data-move\b/, page)
    end
    read_only = Faqieh::View.new(@library, @profile, false)
    settings = read_only.render("/settings", {})
    assert_includes settings, read_only.t(:readonly)
    refute_includes settings, "data-restore"
  end

  def test_queue_refresh_preserves_independent_controls_and_reports_failures
    view = Faqieh::View.new(@library, @profile, false)
    item = media(1).merge("position"=>1)
    @library.enqueue(item)
    @library.store_playlist({"id"=>2,"title"=>"List <2>","media"=>[item]}, confirm: true)
    @library.run("UPDATE media SET state='failed' WHERE id=1")
    rows = -> { view.render("/queue", {"rows"=>"1"}) }
    before = rows.call
    assert_equal 2, before.scan('data-transfer="1"').size
    assert_equal 2, before.scan(view.t(:retry)).size
    assert_includes before, 'List &lt;2&gt;'
    assert_includes before, 'aria-label="Reading &lt;1&gt;"'
    @library.change_request(1, "cancel", owner: 2)
    after = rows.call
    refute_includes after, "data-batch"
    assert_equal 1, after.scan('data-transfer="1"').size
  end
end
