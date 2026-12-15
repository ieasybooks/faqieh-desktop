# frozen_string_literal: true

require "digest"
require_relative "candidate"
require_relative "../../lib/faqieh/view"

module SearchTrial
  class Comparison
    DEPTH = 20
    FILTERS = (Faqieh::Search::FILTERS.values + Faqieh::Search::RANGES.keys + ["sort"]).freeze
    Language = Data.define(:language)

    def self.run(directory, queries)
      path = File.join(directory, "library.sqlite3")
      raise ArgumentError, "Use a closed snapshot" if File.size?("#{path}-wal")
      library = Faqieh::Library.new(directory, readonly: true)
      library.run("BEGIN")
      raise ArgumentError, "Use a fully indexed library" if library.first("SELECT 1 FROM rebuild LIMIT 1")
      comparison = new(library)
      records = queries.map { comparison.compare(it) }
      report = {
        "runtime" => [RUBY_DESCRIPTION, SQLite3::VERSION, SQLite3::SQLITE_VERSION],
        "library_sha256" => Digest::SHA256.file(path).hexdigest,
        "source_sha256" => sources,
        "queries" => records
      }
      [report, comparison.judgments.shuffle]
    ensure
      library&.close
    end

    def self.sources
      root = File.expand_path("../..", __dir__)
      paths = Dir.glob("{bin/search-trial,lib/faqieh/{search,library,view}.rb,test/search_trial/*.rb}", base: root)
      paths.sort.to_h { |path| [path, Digest::SHA256.file(File.join(root, path)).hexdigest] }
    end

    attr_reader :judgments

    def initialize(library)
      @library = library
      @view = Faqieh::View.new(library, Language.new("ar"), false)
      @judgments = []
    end

    def compare(spec)
      query = spec.fetch("q")
      params = spec.fetch("params", {})
      sensitive = spec.fetch("sensitive")
      words = Faqieh::Library.normalize(query).scan(/[[:alnum:]]+/) if query.is_a?(String)
      unless words && words.size.between?(1, 12) && query.length <= 160 && [true, false].include?(sensitive) &&
          params.is_a?(Hash) && (params.keys - FILTERS).empty? && params.values.all?(String)
        raise ArgumentError, "Expected a query, a sensitivity flag and optional transcript filters"
      end
      baseline = Faqieh::Search.new(@library, query, params)
      candidate = Candidate.new(@library, query, params)
      a = baseline.results(0, limit: DEPTH)
      # Only a sparse search can change. All its exact hits fit in A's top
      # 20, so a further 20 in B are sufficient to inspect 20 genuine adds.
      b = candidate.results(0, limit: candidate.expanded? ? DEPTH + a.size : DEPTH)
      exact = a.map { it.fetch("id") }
      added = b.reject { exact.include?(it.fetch("id")) }.take(DEPTH)
      top = b.take(DEPTH)
      pool = (a + top + added).uniq { it.fetch("id") }
      keys = pool.to_h { |row| [row.fetch("id"), SecureRandom.hex(12)] }
      ids = ->(rows) { rows.map { keys.fetch(it.fetch("id")) } }
      passages = pool.to_h do |row|
        id = keys.fetch(row["id"])
        body = row.fetch("body")
        @judgments << {"id"=>id, "q"=>query, "body"=>body, "relevant"=>nil}
        details = row.slice("media_id", "language", "start")
        details["body_sha256"] = Digest::SHA256.hexdigest(body)
        if exact.include?(row["id"])
          details["a_html"] = @view.highlight(body, words, tab: "transcript")
          details["adjacent"] = row["terms"].scan(/[[:alnum:]]+/).each_cons(words.size).include?(words)
        end
        details["b_html"] = candidate.highlight(@view, row) if b.any? { it["id"] == row["id"] }
        [id, details]
      end
      {"q"=>query, "params"=>params, "sensitive"=>sensitive || candidate.negation?, "eligible"=>candidate.eligible?,
       "expanded"=>candidate.expanded?, "a"=>ids.call(a), "b"=>ids.call(top), "added"=>ids.call(added), "passages"=>passages}
    end
  end
end
