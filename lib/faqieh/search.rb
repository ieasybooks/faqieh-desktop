module Faqieh
  class Search
    TABS = %w[transcript media playlists speakers channels].freeze
    ORDER = {
      "newest" => "json_extract(m.metadata,'$.published_at') DESC NULLS LAST",
      "oldest" => "json_extract(m.metadata,'$.published_at') ASC NULLS LAST",
      "shortest" => "json_extract(m.metadata,'$.duration') ASC NULLS LAST",
      "longest" => "json_extract(m.metadata,'$.duration') DESC NULLS LAST"
    }.freeze
    FILTERS = {"speakers"=>"speaker_ids[]","channels"=>"channel_ids[]","playlists"=>"playlist_ids[]"}.freeze
    RANGES = {
      "duration_min" => "json_extract(m.metadata,'$.duration')>=?",
      "duration_max" => "json_extract(m.metadata,'$.duration')<=?",
      "published_from" => "date(json_extract(m.metadata,'$.published_at'))>=?",
      "published_to" => "date(json_extract(m.metadata,'$.published_at'))<=?"
    }.freeze

    attr_reader :tab, :params

    def initialize(library, query, params)
      @library = library
      @params = params
      @tab = TABS.include?(params["tab"]) ? params["tab"] : "transcript"
      @words = Library.normalize(query.to_s[0, 160]).scan(/[[:alnum:]]+/).first(12)
    end

    def selected(key)
      params[FILTERS.fetch(key)].to_s.scan(/\d+/).first(100).map(&:to_i).uniq
    end

    def filters
      return [] if %w[speakers channels].include?(tab)
      tab == "playlists" ? %w[speakers channels] : FILTERS.keys
    end

    def choices(key, after: 0, pinned: false)
      ids = selected(key)
      return [] if pinned && ids.empty?
      args = []
      if key == "playlists"
        from, id, name = "playlists", "id", "title"
        where = ["excluded=0", Collections::SAVED_PLAYLIST]
      else
        raise ArgumentError unless %w[speakers channels].include?(key)
        from, id, name = "authors", "author_id", "name"
        where = ["kind=?", Collections::SAVED_AUTHOR]
        args << key
      end
      if pinned
        where << "#{id} IN (SELECT value FROM json_each(?))"
        args << JSON.generate(ids)
      else
        where << "#{id}>?"
        args << after
        unless @words.empty?
          where << "normalized(#{name}) LIKE ?"
          args << "%#{@words.join('%')}%"
        end
      end
      rows = @library.run("SELECT #{id} AS id,#{name} AS title FROM #{from} WHERE #{where.join(' AND ')} GROUP BY #{id} ORDER BY #{id} LIMIT 100", *args)
      return rows unless pinned
      missing = ids - rows.map { it["id"] }
      rows + missing.map { {"id"=>it, "title"=>"##{it}"} }
    end

    def results(offset)
      return [] if @words.empty? && !%w[media playlists].include?(tab)
      clauses = ["m.saved_at IS NOT NULL"]
      args = []
      filters.each do |key|
        ids = selected(key)
        next if ids.empty?
        if key == "playlists"
          clauses << "EXISTS (SELECT 1 FROM members WHERE media_id=m.id AND playlist_id IN (SELECT value FROM json_each(?)))"
        else
          clauses << "EXISTS (SELECT 1 FROM authors WHERE media_id=m.id AND kind=? AND author_id IN (SELECT value FROM json_each(?)))"
          args << key
        end
        args << JSON.generate(ids)
      end
      if %w[media transcript].include?(tab)
        RANGES.each do |key, sql|
          next if params[key].to_s.empty?
          args << (key.start_with?("duration") ? Integer(params[key]) : params[key])
          clauses << sql
        end
      end
      return [] if @words.empty? && clauses.one?
      sort = ORDER[params["sort"]]
      group = ""
      case tab
      when "transcript"
        select = "p.*,m.title,m.excluded"
        from = "search JOIN passages p ON p.id=search.rowid JOIN media m ON m.id=p.media_id"
        clauses << "search MATCH ?"
        args << @words.map { |word| %("#{word}") }.join(" AND ")
        sort = sort ? "#{sort},m.id,p.start" : "rank,p.id"
      when "media"
        select, from = "m.*", "media m"
        sort = "#{sort || 'm.saved_at DESC'},m.id"
        unless @words.empty?
          from = "media_titles JOIN media m ON m.id=media_titles.rowid"
          clauses << "media_titles MATCH ?"
          args << @words.map { |word| %("#{word}"*) }.join(" AND ")
          sort = "rank,m.id" unless ORDER.key?(params["sort"])
        end
      when "playlists"
        select, title = "l.id,l.title,l.excluded,count(*) AS saved", "l.title"
        from = "playlists l JOIN members b ON b.playlist_id=l.id JOIN media m ON b.media_id=m.id"
        group, sort = "GROUP BY l.id", "l.title"
      else
        select, title = "a.author_id AS id,a.name AS title,count(*) AS saved", "a.name"
        from = "authors a JOIN media m ON a.media_id=m.id"
        clauses << "a.kind=?"
        args << tab
        group, sort = "GROUP BY a.author_id", "a.name"
      end
      if title && !@words.empty?
        clauses << "normalized(#{title}) LIKE ?"
        args << "%#{@words.join('%')}%"
      end
      @library.run(<<~SQL, *args, offset)
        SELECT #{select} FROM #{from} WHERE #{clauses.join(" AND ")} #{group}
        ORDER BY #{sort} LIMIT 50 OFFSET ?
      SQL
    end
  end
end
