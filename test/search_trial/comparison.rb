# frozen_string_literal: true

require "digest"
require_relative "baseline"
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
      raise ArgumentError, "Finish indexing Arabic transcripts first" unless library.arabic_index?
      comparison = new(library)
      records = queries.map { comparison.compare(it) }
      report = {
        "runtime" => [RUBY_DESCRIPTION, SQLite3::VERSION, SQLite3::SQLITE_VERSION, Faqieh::ArabicIndex::REVISION],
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
      paths = Dir.glob("{bin/search-trial,lib/faqieh/{search,library,view,arabic_index}.rb,lib/faqieh/arabic_index.sql,packaging/tokenizer.rb,test/search_trial/*.rb}", base: root)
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
      a = Baseline.new(@library, query, params).results(0, limit: DEPTH).to_h { [it["id"], it] }
      b = Faqieh::Search.new(@library, query, params).results(0, limit: DEPTH).to_h { [it["id"], it] }
      keys = (a.keys | b.keys).to_h { [it, SecureRandom.hex(12)] }
      passages = keys.to_h do |row_id, id|
        row = a[row_id] || b.fetch(row_id)
        body = row.fetch("body")
        @judgments << {"id"=>id, "q"=>query, "body"=>body, "relevant"=>nil}
        details = row.slice("media_id", "language", "start")
        details["body_sha256"] = Digest::SHA256.hexdigest(body)
        details["a_html"] = @view.highlight_passage(a[row_id]) if a.key?(row_id)
        details["b_html"] = @view.highlight_passage(b[row_id]) if b.key?(row_id)
        [id, details]
      end
      {"q"=>query, "params"=>params, "sensitive"=>sensitive, "a"=>keys.values_at(*a.keys), "b"=>keys.values_at(*b.keys),
       "added"=>keys.values_at(*(b.keys - a.keys)), "passages"=>passages}
    end
  end
end
