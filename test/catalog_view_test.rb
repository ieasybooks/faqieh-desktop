require_relative "test_helper"

class CatalogViewTest < DesktopTest
  def setup
    super
    @view = Faqieh::View.new(@library, @profile, false)
  end

  def test_speaker_portraits_keep_the_same_design_on_cards_and_byline
    save(media.merge("speakers"=>[{"id"=>6,"name"=>"Guest"}]))
    byline = @view.render("/downloads", {})
    card = @view.render("/speakers", {})
    layers = ->(html) { html.scan(/<path filter="url\(#marble_filter_[^>]+?transform="([^"]+)"/).flatten }
    assert_equal ["translate(-6 -6) rotate(-246 40 40) scale(1.4)", "translate(-5 5) rotate(-189 40 40) scale(1.3)"], layers.call(byline)
    assert_equal layers.call(byline), layers.call(card)
  end

  def test_channel_result_and_header_use_the_channel_id_for_missing_artwork
    save(media.merge("channels"=>[{"id"=>72, "name"=>"Guest"}]))
    page = @view.render("/channels", {"id"=>"72"})
    result = @view.render("/search/results", {"tab"=>"channels", "q"=>"Guest"})
    [page, result].each { assert_includes it, "rotate(176 40 40)" }
    assert_includes page, "M0,48 C180.0,76"
    assert_includes result, 'class="size-8 overflow-hidden rounded-full"'
  end

  def test_a_background_author_correction_can_finish_while_rendering_the_cover
    save(media.merge("speakers"=>[{"id"=>6,"name"=>"Guest"}]))
    totals = @library.method(:author_totals)
    replacement = media
    @library.define_singleton_method(:author_totals) do |*args|
      totals.call(*args).tap { update_metadata(replacement) }
    end
    assert_includes @view.render("/speakers", {}), "Guest"
    assert_empty @library.collection("speakers")
  end

  def test_file_sizes_use_latin_digits_and_queue_units_on_first_paint
    assert_equal "5.4 MB", @view.bytes(5_400_000)
    assert_equal "3.1 GB", @view.bytes(3_100_000_000)
    assert_equal "1.3 MB", @view.bytes(1_250_000)
    @profile.set("language", "en")
    assert_equal "3.1 GB", Faqieh::View.new(@library, @profile, false).bytes(3_050_000_000)
  end

  def test_lazy_downloads_keep_their_snapshot_during_a_transfer
    49.times { save(media(it + 1)) }
    first = @view.render("/downloads", {})
    url = URI(CGI.unescapeHTML(first[%r{src="(/_desktop/downloads\?[^"]+)"}, 1]))
    save(media(50))
    next_page = @view.render("/downloads", URI.decode_www_form(url.query).to_h)
    cards = (first + next_page).scan(/data-saved-card="(\d+)"/).flatten
    assert_equal (1..49).to_a.reverse, cards.map(&:to_i)
    assert_includes next_page, 'id="batch-2"'
    refute_includes next_page, 'id="batch-3"'
  end

  def test_scoped_playlist_keeps_all_members_and_their_published_positions
    items = [2, 5].map do |number|
      item = media(number).merge("position"=>number, "speakers"=>[{"id"=>number,"name"=>"Speaker #{number}"}])
      save(item)
      item
    end
    @library.store_playlist({"id"=>6,"title"=>"Study","media"=>items}, confirm:true)
    assert_equal 2, @library.collection("speakers", 2, tab: "playlists").first["saved"]
    page = @view.render("/playlists", {"id"=>"6"})
    assert_includes page, 'data-global-search-scope-id-value="6"'
    assert_includes page, 'data-global-search-scope-label-value="Study"'
    assert_includes page, '+1'
    assert_includes page, '>02</bdi>'
    assert_includes page, '>05</bdi>'
    filtered = @view.render("/playlists", {"id"=>"6", "q"=>"5"})
    assert_includes filtered, 'data-saved-card="5"'
    refute_includes filtered, 'data-saved-card="2"'
    empty = @view.render("/playlists", {"id"=>"6", "q"=>"unmatched"})
    assert_includes empty, @view.t(:none)
  end

  def test_missing_drive_preserves_the_app_and_recovery_controls
    view = Faqieh::View.new(@library, @profile, false, issue: "missing")
    %w[playlists speakers channels].each do |path|
      page = view.render("/#{path}", {"id"=>"6"})
      assert_includes page, view.t(:missing)
      assert_includes page, 'data-existing'
    end
  end
end
