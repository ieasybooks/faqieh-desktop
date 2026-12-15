# frozen_string_literal: true

require_relative "../../lib/faqieh/library"
require_relative "forms"

module SearchTrial
  # One instance represents one query and filter selection on a fixed library.
  # Only the evaluation tools load this subclass. The app still uses Search.
  class Candidate < Faqieh::Search
    CUTOFF = 20

    def initialize(library, query, params)
      super
      @forms = Forms.new(query, @words) if tab == "transcript"
    end

    def eligible? = !!@forms&.expression
    def negation? = !!@forms&.verb

    def expanded?
      return false unless eligible? && !params["through"]
      return @expanded unless @expanded.nil?
      return @expanded = false if @library.first("SELECT 1 FROM rebuild LIMIT 1")
      clauses, args = conditions(nil)
      if (bounds = probe_bounds)
        clauses << "search.rowid BETWEEN ? AND ?"
        args.concat(bounds)
      end
      sql = "SELECT p.id FROM #{TRANSCRIPTS} WHERE #{clauses.join(' AND ')} AND search MATCH ? LIMIT ?"
      @exact_ids = @library.run(sql, *args, exact, CUTOFF).map { it["id"] }
      @expanded = @exact_ids.size < CUTOFF
    end

    def highlight(view, row)
      body = row.fetch("body")
      return view.highlight(body, @words, tab: "transcript") unless expanded? && row["language"] == "ar"
      return view.highlight(body, @forms.highlights, tab: "transcript") unless @forms.verb

      # Only mark an attached particle when the following token completes
      # the approved phrase. Keep all original punctuation and diacritics.
      parts = body.scan(/[\p{L}\p{M}\p{N}ـ]+|[^\p{L}\p{M}\p{N}ـ]+/)
      normalized = parts.map { Faqieh::Library.normalize(it) }
      parts.each_with_index.map do |part, i|
        word = normalized[i]
        attached = %w[ولا فلا].include?(word) && normalized[i + 2] == @forms.verb
        escaped = view.h(part)
        attached || @words.include?(word) ? "<mark>#{escaped}</mark>" : escaped
      end.join.gsub(%r{</mark>([[:space:]]+)<mark>}, '\1')
    end

    private

    def exact = @words.map { %("#{it}") }.join(" AND ")

    # FTS otherwise walks every earlier occurrence to find a speaker near
    # the end of the library. Bound that walk when one filter selects one
    # media item. IDs can have gaps, so still apply every original filter.
    def probe_bounds
      filters.each do |key|
        ids = selected(key)
        next unless ids.one?
        media = if key == "playlists"
          @library.run("SELECT media_id FROM members WHERE playlist_id=? LIMIT 2", ids.first)
        else
          @library.run("SELECT media_id FROM authors WHERE kind=? AND author_id=? LIMIT 2", key, ids.first)
        end
        next unless media.one?
        return @library.first("SELECT min(id) lo,max(id) hi FROM passages WHERE media_id=?", media.first["media_id"]).values_at("lo", "hi")
      end
      nil
    end

    def matching(omit: nil)
      return super unless expanded?
      clauses, args = conditions(omit)
      if omit
        # Decide from all filters before opening the requested section. The
        # exact IDs in that wider scope can be different from the probe.
        sql, binds = super
        added = "SELECT m.id FROM #{TRANSCRIPTS} WHERE #{clauses.join(' AND ')} AND p.language='ar' AND search MATCH ?"
        return ["#{sql} UNION #{added}", [*binds, *args, @forms.expression]]
      end

      # A single MATCH returns each passage once, including passages that
      # contain both spellings. Keep A's matches in other languages, too.
      clauses << "search MATCH ?"
      args << (@forms.verb ? "(#{exact}) OR (#{@forms.expression})" : @forms.expression)
      clauses << "(p.language='ar' OR p.id IN (SELECT value FROM json_each(?)))"
      args << JSON.generate(@exact_ids)
      order = ORDER[params["sort"]]
      order = order ? "#{order},m.id,p.start,p.id" : relevance(args)
      sql = "SELECT p.*,m.title,m.excluded,m.metadata FROM #{TRANSCRIPTS} WHERE #{clauses.join(' AND ')} ORDER BY #{order}"
      [sql, args]
    end

    def relevance(args)
      return "rank,p.id" if @exact_ids.empty?
      # Probe at most 19 rowids for adjacent wording. Never scan the full
      # corpus for a common phrase just to promote a few literal matches.
      phrase = %("#{@words.join(' ')}")
      ids = JSON.generate(@exact_ids)
      lookup = "SELECT rowid FROM search WHERE rowid IN (SELECT value FROM json_each(?)) AND search MATCH ?"
      adjacent = @library.run(lookup, ids, phrase).map { it["rowid"] }
      # A passage can contain a loose لا as well as a complete ولا يجوز.
      # Rank that passage with the attached phrases.
      other = @exact_ids
      other -= @library.run(lookup, ids, @forms.expression).map { it["rowid"] } if negation?
      args.push(JSON.generate(adjacent), JSON.generate(other))
      loose, added = @forms.verb ? [2, 1] : [1, 2]
      "CASE WHEN p.id IN (SELECT value FROM json_each(?)) THEN 0 " \
        "WHEN p.id IN (SELECT value FROM json_each(?)) THEN #{loose} ELSE #{added} END,rank,p.id"
    end
  end
end
