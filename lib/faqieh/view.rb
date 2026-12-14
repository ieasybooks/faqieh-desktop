require "erb"
require "cgi"

module Faqieh
  class View
    DIRECTORY = File.expand_path("../../views", __dir__)
    UI = File.expand_path("../../public/ui", __dir__)
    ICONS = JSON.parse(File.read(File.join(UI, "icons.json"))).freeze
    LABELS = JSON.parse(File.read(File.join(DIRECTORY, "labels.json"))).freeze

    def initialize(library, profile, online)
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
        @languages = @library.run("SELECT language FROM transcripts WHERE media_id=? ORDER BY language", @id).map { it["language"] }
        @language = @languages.include?(@params["language"]) ? @params["language"] : @languages.first
        @segments = @library.run("SELECT * FROM passages WHERE media_id=? AND language=? ORDER BY start", @id, @language)
      when "search"
        @results = @library.search(@query, offset: @offset)
      when "downloads"
        order = params["sort"] == "size" ? "total" : "saved_at"
        @items = @library.run("SELECT * FROM media WHERE saved_at IS NOT NULL ORDER BY #{order} DESC LIMIT 50 OFFSET ?", @offset)
      when "queue"
        @items = @library.run("SELECT * FROM media WHERE saved_at IS NULL ORDER BY individual DESC,queued_at LIMIT 100")
      end
      content = partial(%w[speakers channels playlists].include?(@tab) ? "groups" : @tab)
      values = {"title" => h(@title), "query" => h(@query), "content" => content}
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
    def bytes(size) = format("%.1f MB", size / 1_048_576.0)
    def duration(row) = time(JSON.parse(row["metadata"])["duration"])

    def highlight(text)
      words = Library.normalize(@query).scan(/[[:alnum:]]+/)
      text.scan(/[\p{L}\p{M}\p{N}ـ]+|[^\p{L}\p{M}\p{N}ـ]+/).map do |part|
        escaped = h(part)
        words.include?(Library.normalize(part)) ? "<mark>#{escaped}</mark>" : escaped
      end.join
    end

    def link(path, **changes)
      query = URI.encode_www_form(@params.merge(changes.transform_keys(&:to_s)).compact)
      h("/_desktop/#{path}?#{query}")
    end
  end
end
