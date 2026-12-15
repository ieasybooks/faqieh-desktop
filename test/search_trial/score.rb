# frozen_string_literal: true

module SearchTrial
  # Each query has equal weight, regardless of how many new results it has.
  class Score
    SAMPLES = 10_000
    SEED = 13

    def initialize(report, judgments)
      @queries = report.fetch("queries")
      pool = @queries.flat_map { it.fetch("passages").keys }
      @labels = judgments.to_h { |j| [j.fetch("id"), j.fetch("relevant")] }
      unless @labels.size == judgments.size && @labels.keys.sort == pool.sort && @labels.values.all? { [true, false].include?(it) }
        raise ArgumentError, "Each pooled passage needs exactly one yes/no judgment from this run"
      end
      rows = judgments.to_h { [it.fetch("id"), it] }
      @queries.each do |query|
        query.fetch("passages").each do |id, details|
          row = rows.fetch(id)
          unless row.fetch("q") == query.fetch("q") && Digest::SHA256.hexdigest(row.fetch("body")) == details.fetch("body_sha256")
            raise ArgumentError, "The query or passage changed during judging"
          end
        end
      end
    end

    def report
      measured = @queries.select { it["added"].any? }
      precision = measured.map { hits(it["added"]).fdiv(it["added"].size) }
      lower = lower_bound(precision)
      sparse = @queries.select { it["a"].size < 20 }
      positives = sparse.select { hits(it["passages"].keys).positive? }
      recall = %w[a b].to_h do |method|
        [method, mean(positives.map { hits(it[method]).fdiv(hits(it["passages"].keys)) })]
      end
      sensitive = measured.select { it["sensitive"] }
      errors = sensitive.sum { it["added"].size - hits(it["added"]) }
      distinct = @queries.map { Faqieh::Library.normalize(it["q"]).scan(/[[:alnum:]]+/) }.uniq.size
      verdict = if errors.positive?
        "failed_sensitive"
      elsif distinct != @queries.size || distinct < 60 || measured.size < 30 || positives.empty?
        "inconclusive"
      elsif mean(precision) >= 0.90 && lower >= 0.85 && recall["b"] > recall["a"]
        "passed_numeric_checks"
      else
        "failed_numeric_checks"
      end
      {
        "verdict"=>verdict, "queries"=>@queries.size, "distinct_queries"=>distinct,
        "eligible"=>@queries.count { it["eligible"] }, "expanded"=>@queries.count { it["expanded"] },
        "with_additions"=>measured.size, "judged_additions"=>measured.sum { it["added"].size },
        "mean_added_precision"=>mean(precision), "lower_95"=>lower,
        "sensitive_additions"=>sensitive.sum { it["added"].size }, "new_sensitive_errors"=>errors,
        "sparse"=>sparse.size, "sparse_without_relevant"=>sparse.size - positives.size,
        "sparse_recall_at_20"=>recall, "zero_hit_queries"=>sparse.count { it["a"].empty? },
        "recovered_zero_hit_queries"=>sparse.count { it["a"].empty? && hits(it["b"]).positive? },
        "precision_at_10"=>%w[a b].to_h { |m| [m, mean(@queries.map { hits(it[m].take(10)) / 10.0 })] },
        "first_relevant_rank"=>@queries.map { |q| %w[a b].map { |m| q[m].index { @labels.fetch(it) }&.next } }
      }
    end

    private

    def hits(ids) = ids.count { @labels.fetch(it) }
    def mean(values) = values.empty? ? nil : values.sum.fdiv(values.size)

    def lower_bound(values)
      return if values.empty?
      return 0.05**(1.0 / values.size) if values.all?(1.0)
      rng = Random.new(SEED)
      samples = Array.new(SAMPLES) { values.size.times.sum { values.sample(random: rng) }.fdiv(values.size) }
      samples.sort.fetch(SAMPLES / 20 - 1)
    end
  end
end
