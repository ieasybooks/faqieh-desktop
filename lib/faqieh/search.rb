module Faqieh
  class Search
    TABS = %w[transcript media playlists speakers channels].freeze
    TRANSCRIPTS = "search JOIN passages p ON p.id=search.rowid JOIN media m ON m.id=p.media_id".freeze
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

    def pinned(key)
      ids = selected(key)
      return [] if ids.empty?
      rows = if key == "playlists"
        @library.run("SELECT id,title FROM playlists WHERE id IN (SELECT value FROM json_each(?)) AND #{Collections::SAVED_PLAYLIST}", JSON.generate(ids))
      else
        @library.run("SELECT author_id id,min(name) title FROM authors WHERE author_id IN (SELECT value FROM json_each(?)) AND kind=? AND #{Collections::SAVED_AUTHOR} GROUP BY author_id", JSON.generate(ids), key)
      end
      labels = rows.to_h { |row| [row["id"], row["title"]] }
      ids.map { |id| [id.to_s, labels[id] || "##{id}"] }
    end

    def results(offset, limit: 50)
      return [] if @words.empty? && !%w[media playlists].include?(tab)
      return [] if @words.empty? && filters.none? { selected(it).any? } && RANGES.keys.none? { params[it] }
      sql, args = matching
      @library.run("#{sql} LIMIT ? OFFSET ?", *args, limit, offset)
    end

    # Match the active tab and the other filters, leaving this section open
    # to additional choices even after one option is selected.
    def choices(key, offset: 0, limit: 51)
      raise ArgumentError unless FILTERS.key?(key)
      source, args = matching(omit: key)
      if key == "playlists"
        fields = "l.id AS id,l.title AS title"
        join = "JOIN members b ON b.media_id=hits.id JOIN playlists l ON l.id=b.playlist_id"
        name = "l.title"
      else
        fields = "a.author_id AS id,a.name AS title"
        join = "JOIN authors a ON a.media_id=hits.id AND a.kind=?"
        name = "a.name"
        args << key
      end
      term = Library.normalize(params["term"].to_s[0,160]).scan(/[[:alnum:]]+/)
      condition = "WHERE normalized(#{name}) LIKE ?" if term.any?
      args << "%#{term.join('%')}%" if term.any?
      @library.run(<<~SQL, *args, limit, offset)
        WITH hits AS (#{source}), options AS (SELECT #{fields} FROM hits #{join} #{condition})
        SELECT id,min(title) title FROM options GROUP BY id ORDER BY title,id LIMIT ? OFFSET ?
      SQL
    end

    private

    def conditions(omit)
      clauses = ["m.saved_at IS NOT NULL"]
      args = []
      filters.each do |key|
        next if key == omit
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
      [clauses, args]
    end

    def matching(omit: nil)
      clauses, args = conditions(omit)
      sort = ORDER[params["sort"]]
      group = ""
      case tab
      when "transcript"
        return ["SELECT m.id FROM media m WHERE #{clauses.join(' AND ')}", args] if @words.empty?
        select = "p.*,m.title,m.excluded,m.metadata"
        from = TRANSCRIPTS
        if params["through"]
          clauses << "p.id<=?"
          args << params["through"].to_i
        end
        clauses << "search MATCH ?"
        args << @words.map { |word| %("#{word}") }.join(" AND ")
        # BM25 changes as the index grows. A partial list needs stable pages until Refresh.
        sort = sort ? "#{sort},m.id,p.start,p.id" : params["through"] ? "p.id" : "rank,p.id"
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
        select, title = "l.id,l.title,l.excluded,l.image,count(*) AS saved", "l.title"
        from = "playlists l JOIN members b ON b.playlist_id=l.id JOIN media m ON b.media_id=m.id"
        group, sort = "GROUP BY l.id", "l.title,l.id"
      else
        select, title = "a.author_id AS id,min(a.name) AS title,count(*) AS saved", "a.name"
        from = "authors a JOIN media m ON a.media_id=m.id"
        clauses << "a.kind=?"
        args << tab
        group, sort = "GROUP BY a.author_id", "title,a.author_id"
      end
      if title && !@words.empty?
        clauses << "normalized(#{title}) LIKE ?"
        args << "%#{@words.join('%')}%"
      end
      fields = omit ? "DISTINCT m.id" : select
      sql = "SELECT #{fields} FROM #{from} WHERE #{clauses.join(" AND ")}"
      sql += " #{group} ORDER BY #{sort}" unless omit
      [sql, args]
    end
  end
end
