require "erb"
require "cgi/escape"

module Faqieh
  class View
    DIRECTORY = File.expand_path("../../views", __dir__)
    UI = File.expand_path("../../public/ui", __dir__)
    ICONS = JSON.parse(File.read(File.join(UI, "icons.json"))).freeze
    LABELS = JSON.parse(File.read(File.join(DIRECTORY, "labels.json"))).freeze

    def initialize(library, profile, online, issue: nil, recent: [])
      @recent = recent
      @issue = issue
      @library, @profile, @online = library, profile, online
      @lang = profile.language
    end

    def render(path, params)
      @params = params.transform_values { it.to_s.dup.force_encoding("UTF-8").scrub }
      @query = @params["q"].to_s[0, 160]
      @tab = path.split("/")[1]
      @title = t(@tab)
      @page = params["page"].to_i.clamp(1, 1_000_000)
      @offset = (@page - 1) * 50
      case @tab
      when "media"
        @item = @library.saved(Integer(path.split("/").last)) || raise(WEBrick::HTTPStatus::NotFound)
        @title = @item["title"]
        @id = @item["id"]
        if @params["list"]
          @list = Integer(@params["list"])
          @next = @library.first(<<~SQL, @list, @id)
            SELECT b.media_id,b.position,m.title FROM members a JOIN members b ON b.playlist_id=a.playlist_id
              JOIN media m ON m.id=b.media_id WHERE a.playlist_id=? AND a.media_id=? AND b.position>a.position
              AND m.saved_at IS NOT NULL ORDER BY b.position LIMIT 1
          SQL
        end
        @languages = @library.run("SELECT language FROM transcripts WHERE media_id=? ORDER BY language", @id).map { it["language"] }
        @language = @languages.include?(@params["language"]) ? @params["language"] : @languages.first
        @segments = @library.run("SELECT * FROM passages WHERE media_id=? AND language=? ORDER BY start", @id, @language)
      when "search"
        @library.synchronize do
          @progress = @library.rebuild_progress
          @search = Search.new(@library, @query, @params)
          @results = @search.results(@offset)
        end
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
      content = partial(%w[speakers channels playlists].include?(@tab) ? "groups" : @tab)
      content = partial("storage") + content if @library.read_only? && !(@issue && @tab == "downloads")
      section = %w[media queue].include?(@tab) ? "downloads" : @tab
      values = {"title" => h(@title), "section" => h(section), "content" => content}
      File.read(File.join(UI, "#{@lang}.html")).gsub(/\{\{(\w+)\}\}/) { values.fetch($1) }
    end

    def partial(name, **locals)
      context = binding
      locals.each { |key, value| context.local_variable_set(key, value) }
      ERB.new(File.read(File.join(DIRECTORY, "#{name}.erb")), eoutvar: "_#{name}").result(context)
    end

    def h(value) = CGI.escapeHTML(value.to_s)
    def t(key) = LABELS.fetch(key.to_s).fetch(@lang == "ar" ? 0 : 1)
    def icon(key) = ICONS.fetch(key)
    def time(value) = format("%02d:%02d", value.to_i / 60, value.to_i % 60)
    def bytes(size) = format("%.1f MB", size / 1_000_000.0)

    def media_link(row, **query)
      query[:list] = @playlist["id"] if @playlist
      suffix = query.empty? ? "" : "?#{h(URI.encode_www_form(query))}"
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

    def group_image(row)
      return @library.picture("playlist", row["id"], row["image"]) if @tab == "playlists"
      media = @library.first("SELECT m.id,m.metadata FROM media m JOIN authors a ON m.id=a.media_id WHERE a.kind=? AND a.author_id=? AND m.saved_at IS NOT NULL LIMIT 1", @tab, row["id"])
      author = JSON.parse(media["metadata"])[@tab].find { it["id"] == row["id"] }
      @library.picture("media", media["id"], author["image"])
    end

    def highlight(text)
      words = Library.normalize(@query).scan(/[[:alnum:]]+/)
      text.scan(/[\p{L}\p{M}\p{N}ـ]+|[^\p{L}\p{M}\p{N}ـ]+/).map do |part|
        escaped = h(part)
        words.include?(Library.normalize(part)) ? "<mark>#{escaped}</mark>" : escaped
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
