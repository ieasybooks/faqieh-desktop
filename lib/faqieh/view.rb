require "erb"
require_relative "components"
require_relative "reader"
require_relative "search_view"
require_relative "catalog_view"
require "cgi/escape"

module Faqieh
  class View
    include Components
    include Reader
    include SearchView
    include CatalogView
    DIRECTORY = File.expand_path("../../views", __dir__)
    UI = File.expand_path("../../public/ui", __dir__)
    # APT can replace the installed files while this window is running.
    PAGES = Dir.glob("*.html", base: UI).to_h do |name|
      [name, File.read(File.join(UI, name), encoding: "UTF-8").freeze]
    end.freeze
    PARTIALS = Dir.glob("*.erb", base: DIRECTORY).to_h do |file|
      name = File.basename(file, ".erb")
      [name, ERB.new(File.read(File.join(DIRECTORY, file), encoding: "UTF-8"), eoutvar: "_#{name}")]
    end.freeze
    ICONS = JSON.parse(File.binread(File.join(UI, "icons.json"))).freeze
    LABELS = JSON.parse(File.binread(File.join(DIRECTORY, "labels.json"))).freeze

    def initialize(library, profile, online, issue: nil, journal_path: nil, recent: [], version: 0, request_url: nil)
      @recent, @version, @request_url = recent, version, request_url
      @issue, @journal_path = issue, journal_path
      @library, @profile, @online = library, profile, online
      @lang = profile.language
    end

    def render(path, params)
      @params = params.transform_values { it.to_s.dup.force_encoding("UTF-8").scrub }
      @query = @params["q"].to_s[0, 160]
      @search = nil
      @playlist = nil
      @page = @params["page"].to_i.clamp(1, 1_000_000)
      case path
      when "/chrome" then return partial("chrome")
      when "/search/results" then return search_results
      when %r{\A/search/filters/(playlists|speakers|channels)\z} then return search_options($1)
      when %r{\A/media/(\d+)/transcript_segments\z} then return transcript_frame($1.to_i)
      when %r{\A/playlists/(\d+)/items\z} then return playlist_frame($1.to_i)
      end
      return render("/downloads", {}) if @issue && path.match?(%r{\A/(?:media/|speakers|channels|playlists)})
      @tab = path.split("/")[1]
      @title = t(@tab)
      @group = @more = @series = nil
      @offset = (@page - 1) * CATALOG_SIZE
      case @tab
      when "media"
        @item = @library.saved(Integer(path.split("/").last)) || raise(WEBrick::HTTPStatus::NotFound)
        if @params["v"] && @params["v"] != JSON.parse(@item["metadata"])["audio_version"].to_s
          raise WEBrick::HTTPStatus::NotFound
        end
        @title = @item["title"]
        @id = @item["id"]
      when "queue"
        @items = @library.queue
        return partial("rows") if @params["rows"] == "1"
      when "downloads", "speakers", "channels", "playlists"
        load_catalog
        return catalog_chunk if @params["batch"] && @page > 1
      end
      content = case @tab
      when "settings" then component(:settings, html: {preferences: partial("settings")})
      when "media" then reader
      when "search" then search_workspace
      when "speakers", "channels", "playlists" then catalog_page
      else partial(@tab)
      end
      content = partial("storage") + content if @library.read_only? && !(@issue && @tab == "downloads")
      section = %w[media queue].include?(@tab) ? "downloads" : @tab
      fields = {title: @title, section:, recent: JSON.generate(@recent), version: @version}
      fields.merge!(scope_filter: (@tab if @group), scope_id: @group, scope_label: (@title if @group))
      name = @tab == "search" ? "#{@lang}-search" : @lang
      fill(PAGES.fetch("#{name}.html"), fields, {content:, scope: search_scope})
    end

    def partial(name, **locals)
      context = binding
      locals.each { |key, value| context.local_variable_set(key, value) }
      PARTIALS.fetch(name).result(context)
    end

    def h(value) = CGI.escapeHTML(value.to_s)
    def t(key) = LABELS.fetch(key.to_s).fetch(@lang == "ar" ? 0 : 1)
    def icon(key) = ICONS.fetch(key)
    def bytes(size)
      unit = size >= 1_000_000_000 ? 1_000_000_000 : 1_000_000
      amount = format("%.1f", Rational(size, unit).round(1))
      amount = amount.tr("0-9.", "٠-٩٫") if @lang == "ar"
      "#{amount} #{unit == 1_000_000 ? "MB" : "GB"}"
    end

    def media_link(row, **query)
      query[:list] = @playlist["id"] if @playlist
      suffix = query.empty? ? "" : "?#{URI.encode_www_form(query)}"
      prefix = @online && !query.key?(:t) && row["excluded"] != 1 ? "/#{@lang}" : "/_desktop"
      "#{prefix}/media/#{row["media_id"] || row["id"]}#{suffix}"
    end

    def number(n) = @lang == "ar" ? n.to_s.tr("0-9", "٠-٩") : n

    def coverage(done, total) = "#{number(done)} #{t(:of)} #{number(total)}"

    def new_media(count)
      return "#{count} new media" if @lang == "en"
      case count
      when 1 then "مادة جديدة"
      when 2 then "مادتان جديدتان"
      when 3..10 then "#{number(count)} مواد جديدة"
      else "#{number(count)} مادة جديدة"
      end
    end

    def group_link(row, kind = @tab)
      id = row.fetch("id")
      (@online || kind == "playlists") && row["excluded"] != 1 ? "/#{@lang}/#{kind}/#{id}" : "/_desktop/#{kind}?id=#{id}"
    end

    def group_cover(row, kind, compact: false)
      digest = group_image(row, kind)
      return %(<img class="size-full object-cover" loading="lazy" src="/_desktop/images/#{h(digest)}" alt="">) if digest
      return %(<span data-cover-placeholder>#{icon("list-end")}</span>) if kind == "playlists"
      return portrait(row["title"]) if kind == "speakers"
      avatar = portrait(row["id"])
      return avatar unless compact
      %(<div class="flex size-full items-center justify-center"><div class="size-8 overflow-hidden rounded-full">#{avatar}</div></div>)
    end

    def group_image(row, kind = @tab)
      return @library.picture("playlist", row["id"], row["image"]) if kind == "playlists"
      media = @library.first("SELECT m.id,m.metadata FROM media m JOIN authors a ON m.id=a.media_id WHERE a.kind=? AND a.author_id=? AND m.saved_at IS NOT NULL LIMIT 1", kind, row["id"])
      # A catalog correction can remove the last association after the list loads.
      return unless media
      author = JSON.parse(media["metadata"])[kind].find { it["id"] == row["id"] }
      @library.picture("media", media["id"], author["image"]) if author
    end

    # FTS5 reports spans in normalized terms. Map them to the original
    # graphemes so the reader sees the recorded spelling and diacritics.
    def highlight_passage(row)
      body = row.fetch("body")
      pieces = row.fetch("marked").split(Search::MARK, -1)
      return h(body) unless pieces.join == row.fetch("terms")
      pieces = original_spans(body, pieces) if body != row["terms"]
      pieces.map.with_index { |text, i| i.odd? ? "<mark>#{h(text)}</mark>" : h(text) }.join.gsub(%r{</mark>([[:space:]]+)<mark>}, '\1')
    end

    # A single ligature can expand to several normalized words. Highlight
    # the whole grapheme if any of those characters matched.
    def original_spans(body, pieces)
      mask = pieces.map.with_index { |text, i| (i.odd? ? "1" : "0") * text.length }.join
      offset = 0
      spans = [+""]
      body.each_grapheme_cluster do |cluster|
        width = Library.normalize(cluster).length
        if width.positive?
          matched = mask.byteslice(offset, width).include?("1")
          spans << +"" if matched != spans.size.even?
          offset += width
        end
        spans.last << cluster
      end
      spans
    end

    def highlight(text, words = Library.normalize(@query).scan(/[[:alnum:]]+/), tab: nil)
      text.scan(/[\p{L}\p{M}\p{N}ـ]+|[^\p{L}\p{M}\p{N}ـ]+/).map do |part|
        escaped = h(part)
        word = Library.normalize(part)
        matched = case tab
        when "media" then word.start_with?(*words)
        else words.any? { word.include?(it) }
        end
        matched ? "<mark>#{escaped}</mark>" : escaped
      end.join.gsub(%r{</mark>([[:space:]]+)<mark>}, '\1')
    end

    def full_search
      params = @params.slice(*Search::RANGES.keys, "sort")
      params.merge!("q" => @query, "tab" => @search.tab, "from_downloads" => "1")
      @search.filters.each do |key|
        ids = @search.selected(key)
        params[Search::FILTERS.fetch(key)] = ids if ids.any?
      end
      h("/#{@lang}/search/page?#{URI.encode_www_form(params)}")
    end

    def link(path, **changes)
      query = URI.encode_www_form(@params.merge(changes.transform_keys(&:to_s)).compact)
      h("/_desktop/#{path}?#{query}")
    end
  end
end
