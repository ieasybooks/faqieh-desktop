module Faqieh
  class Search
    TABS = %w[transcript media playlists speakers channels].freeze
    PAGE_SIZE = 10
    Expired = Class.new(StandardError)
    SAVED_MEDIA = "m.saved_at IS NOT NULL".freeze
    # The marker stays internal. Only escaped text from the original passage
    # is ever inserted into the HTML.
    MARK = SecureRandom.hex(16).freeze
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
      @query = Library.normalize(query.to_s[0, 160])
      @words = @query.scan(/[[:alnum:]]+/).first(12)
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
      sql, args = ranked_page_query(offset, limit)
      if sql
        rows = @library.run(sql, *args)
        # Media metadata is never NULL. If a passage or its saved media is
        # missing, retry with both joins before LIMIT to refill the page.
        return rows if rows.all? { it["metadata"] }
      end
      if offset.positive? && params["_list"]
        history = @library.search_history(params["_list"])
        raise Expired unless history && history.size >= offset
        seen = history.take(offset)
      end
      sql, args = matching(seen:)
      @library.run("#{sql} LIMIT ? OFFSET ?", *args, limit, offset - (seen&.size || 0))
    end

    def page(offset)
      @library.synchronize do
        rows = results(offset, limit: PAGE_SIZE + 1)
        if %w[transcript media].include?(tab) && rows.size > PAGE_SIZE
          if offset.zero?
            params["_list"] = @library.start_search
            if tab == "transcript"
              params["last_passage"] = @library.first("SELECT max(id) AS last FROM passages")["last"]
            else
              params["saved_before"] = @library.first("SELECT max(saved_at) AS last FROM media")["last"]
            end
          end
          # New, even nonmatching, documents change BM25 scores. Exclude IDs the
          # reader has seen instead of skipping a newly ranked prefix by count.
          history = @library.search_history(params["_list"]) if params["_list"]
          history[offset..] = rows.take(PAGE_SIZE).map { it["id"] } if history && history.size >= offset
        end
        rows
      end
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

    def transcript_table
      # Keep English word boundaries and use the tokenizer for Arabic and digit folding.
      return "search" unless @words.any? { it.match?(/[\p{Arabic}0-9]/) }
      return "search" if params["_standard"] == "1"
      @library.arabic_index? ? "arabic_search" : "search"
    end

    def passage_fields(table, allow_missing: false)
      marked = "highlight(#{table},0,'#{MARK}','#{MARK}')"
      # FTS5 cannot read the original text of a stale index entry.
      marked = "CASE WHEN p.id IS NOT NULL THEN #{marked} END" if allow_missing
      "p.*,m.title,m.excluded,m.metadata,#{marked} AS marked"
    end

    def ranked_page_query(offset, limit)
      return unless tab == "transcript" && offset.zero? && limit == PAGE_SIZE + 1
      return if params["through"] || params["last_passage"] || ORDER[params["sort"]] || conditions(nil).first != [SAVED_MEDIA]
      return unless transcript_table == "arabic_search"

      # Rank only IDs in FTS5. CROSS JOIN keeps the small page on the outside
      # of the second MATCH, which provides the positions needed by highlight().
      sql = <<~SQL
        WITH best AS MATERIALIZED (
          SELECT rowid AS id,rank AS score FROM arabic_search
          WHERE arabic_search MATCH ?1 ORDER BY rank,rowid LIMIT ?2
        )
        SELECT #{passage_fields("arabic_search", allow_missing: true)}
        FROM best
        CROSS JOIN arabic_search ON arabic_search.rowid=best.id
        LEFT JOIN passages p ON p.id=best.id
        LEFT JOIN media m ON m.id=p.media_id AND #{SAVED_MEDIA}
        WHERE arabic_search MATCH ?1
        ORDER BY best.score,best.id
      SQL
      [sql, [expression("arabic_search"), limit]]
    end

    def expression(table)
      words = @words
      if table == "arabic_search"
        # Let the tokenizer see punctuation inside words and numbers (2:255).
        # Omit chunks it drops entirely, without passing stems back through it.
        chunks = @query.scan(/[^[:space:]\x00]+/).first(12)
        words = @library.run(<<~SQL, JSON.generate(chunks)).map { it["value"] }
          SELECT value FROM json_each(?) WHERE sqlite_tokenizer_ar_analyze_json(value)<>'[]'
        SQL
      end
      words.empty? ? '""' : words.map { |word| %("#{word.gsub('"', '""')}") }.join(" AND ")
    end

    def conditions(omit)
      clauses = [SAVED_MEDIA]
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

    def matching(omit: nil, seen: nil)
      clauses, args = conditions(omit)
      sort = ORDER[params["sort"]]
      group = ""
      case tab
      when "transcript"
        return ["SELECT m.id FROM media m WHERE #{clauses.join(' AND ')}", args] if @words.empty?
        table = transcript_table
        select = passage_fields(table)
        from = "#{table} JOIN passages p ON p.id=#{table}.rowid JOIN media m ON m.id=p.media_id"
        if (last = params["through"] || params["last_passage"])
          clauses << "p.id<=?"
          args << last.to_i
        end
        clauses << "#{table} MATCH ?"
        args << expression(table)
        # BM25 changes as the index grows. A partial list needs stable pages until Refresh.
        sort = sort ? "#{sort},m.id,p.start,p.id" : params["through"] ? "p.id" : "rank,p.id"
      when "media"
        select, from = "m.*", "media m"
        if params["saved_before"]
          clauses << "m.saved_at<=?"
          args << params["saved_before"].to_f
        end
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
      if seen&.any? && %w[transcript media].include?(tab)
        clauses << "#{tab == 'transcript' ? 'p' : 'm'}.id NOT IN (SELECT value FROM json_each(?))"
        args << JSON.generate(seen)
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
