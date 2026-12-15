require "erb"
require_relative "components"
require_relative "reader"
require_relative "search_view"
require "cgi/escape"

module Faqieh
  class View
    include Components
    include Reader
    include SearchView
    DIRECTORY = File.expand_path("../../views", __dir__)
    UI = File.expand_path("../../public/ui", __dir__)
    ICONS = JSON.parse(File.read(File.join(UI, "icons.json"))).freeze
    LABELS = JSON.parse(File.read(File.join(DIRECTORY, "labels.json"))).freeze

    def initialize(library, profile, online, issue: nil, recent: [], version: 0, request_url: nil)
      @recent, @version, @request_url = recent, version, request_url
      @issue = issue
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
      when "/search/results" then return search_results
      when %r{\A/search/filters/(playlists|speakers|channels)\z} then return search_options($1)
      when %r{\A/media/(\d+)/transcript_segments\z} then return transcript_frame($1.to_i)
      when %r{\A/playlists/(\d+)/items\z} then return playlist_frame($1.to_i)
      end
      @tab = path.split("/")[1]
      @title = t(@tab)
      @offset = (@page - 1) * 50
      case @tab
      when "media"
        @item = @library.saved(Integer(path.split("/").last)) || raise(WEBrick::HTTPStatus::NotFound)
        @title = @item["title"]
        @id = @item["id"]
      when "downloads"
        order = params["sort"] == "size" ? "total" : "saved_at"
        @items = @library.run("SELECT * FROM media WHERE saved_at IS NOT NULL ORDER BY #{order} DESC LIMIT 50 OFFSET ?", @offset)
      when "queue"
        @items = @library.queue
      when "speakers", "channels", "playlists"
        @group = Integer(@params["id"]) if @params["id"]
        @items = @library.collection(@tab, @group, offset: @offset)
        if @group
          if @tab == "playlists"
            @playlist = @library.playlist(@group) || raise(WEBrick::HTTPStatus::NotFound)
            @title = @playlist["title"]
            @items_count = @library.first("SELECT count(*) n FROM media m JOIN members b ON m.id=b.media_id WHERE b.playlist_id=? AND m.saved_at IS NOT NULL", @group)["n"]
          else
            @title = @library.first("SELECT name FROM authors WHERE kind=? AND author_id=? AND #{Collections::SAVED_AUTHOR}", @tab, @group)&.fetch("name") || @title
          end
        end
      end
      content = case @tab
      when "media" then reader
      when "search" then search_workspace
      when "speakers", "channels", "playlists" then partial("groups")
      else partial(@tab)
      end
      content = partial("storage") + content if @library.read_only? && !(@issue && @tab == "downloads")
      section = %w[media queue].include?(@tab) ? "downloads" : @tab
      fields = {title: @title, section:, recent: JSON.generate(@recent), version: @version}
      name = @tab == "search" ? "#{@lang}-search" : @lang
      fill(File.read(File.join(UI, "#{name}.html")), fields, {content:, scope: search_scope})
    end

    def partial(name, **locals)
      context = binding
      locals.each { |key, value| context.local_variable_set(key, value) }
      ERB.new(File.read(File.join(DIRECTORY, "#{name}.erb")), eoutvar: "_#{name}").result(context)
    end

    def h(value) = CGI.escapeHTML(value.to_s)
    def t(key) = LABELS.fetch(key.to_s).fetch(@lang == "ar" ? 0 : 1)
    def icon(key) = ICONS.fetch(key)
    def bytes(size) = format("%.1f MB", size / 1_000_000.0)

    def media_link(row, **query)
      query[:list] = @playlist["id"] if @playlist
      suffix = query.empty? ? "" : "?#{URI.encode_www_form(query)}"
      prefix = @online && row["excluded"] != 1 ? "/#{@lang}" : "/_desktop"
      "#{prefix}/media/#{row["media_id"] || row["id"]}#{suffix}"
    end

    def number(n) = @lang == "ar" ? n.to_s.tr("0-9", "٠-٩") : n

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
      @online && row["excluded"] != 1 ? "/#{@lang}/#{kind}/#{id}" : "/_desktop/#{kind}?id=#{id}"
    end

    def group_cover(row, kind)
      digest = group_image(row, kind)
      return %(<img class="size-full object-cover" loading="lazy" src="/_desktop/images/#{h(digest)}" alt="">) if digest
      %(<span class="grid size-full place-items-center">#{icon(kind == "speakers" ? "users" : kind == "channels" ? "radio" : "list-end")}</span>)
    end

    def group_image(row, kind = @tab)
      return @library.picture("playlist", row["id"], row["image"]) if kind == "playlists"
      media = @library.first("SELECT m.id,m.metadata FROM media m JOIN authors a ON m.id=a.media_id WHERE a.kind=? AND a.author_id=? AND m.saved_at IS NOT NULL LIMIT 1", kind, row["id"])
      author = JSON.parse(media["metadata"])[kind].find { it["id"] == row["id"] }
      @library.picture("media", media["id"], author["image"])
    end

    def highlight(text, words = Library.normalize(@query).scan(/[[:alnum:]]+/))
      text.scan(/[\p{L}\p{M}\p{N}ـ]+|[^\p{L}\p{M}\p{N}ـ]+/).map do |part|
        escaped = h(part)
        word = Library.normalize(part)
        words.any? { word.include?(it) } ? "<mark>#{escaped}</mark>" : escaped
      end.join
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
