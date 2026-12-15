# frozen_string_literal: true

module SearchTrial
  # Reviewed spellings only. The left-hand side of the lookup retains hamza
  # even though the searchable values in the existing index do not.
  class Forms
    FAMILIES = [
      %w[قرآن القرآن والقرآن بالقرآن للقرآن],
      %w[علم العلم والعلم بالعلم للعلم],
      %w[فقه الفقه والفقه بالفقه للفقه],
      %w[وضوء الوضوء والوضوء بالوضوء للوضوء],
      %w[واجب الواجب والواجب بالواجب للواجب],
      %w[وجوب الوجوب والوجوب بالوجوب للوجوب],
      %w[نبي النبي والنبي بالنبي للنبي],
      %w[سنة السنة والسنة بالسنة للسنة],
      %w[حج الحج والحج بالحج للحج],
      %w[إيمان الإيمان والإيمان بالإيمان للإيمان],
      %w[بيع البيع والبيع بالبيع للبيع],
      %w[ولاية الولاية والولاية بالولاية للولاية],
      %w[ذبح الذبح والذبح بالذبح للذبح]
    ].each(&:freeze).freeze

    LOOKUP = FAMILIES.each_with_object({}) do |family, table|
      values = family.map { Faqieh::Library.normalize(it) }.freeze
      family.zip(values).each do |spelling, folded|
        table[spelling] = table[folded] = values
      end
    end.merge(
      # Only in this direction. The index cannot distinguish إلهام from
      # الهام or إلحاد from الحادّ when adding the bare spelling.
      "إلهام" => %w[الهام الالهام].freeze,
      "إلحاد" => %w[الحاد الالحاد].freeze
    ).freeze

    LITERAL = %w[لا ولا فلا لم ولم فلم لن ولن فلن ما وما فما ليس ليست ليسوا غير الا
                 الله والله بالله لله اللهم تالله له لهم عليه وسلم].freeze
    VERBS = %w[يجوز يصح].freeze

    attr_reader :expression, :highlights, :verb

    def initialize(query, words)
      # Align the original spellings with the same 12 normalized terms A
      # uses. Fall back on any mixed script, digit or ambiguous segmentation.
      raw = query.to_s[0, 160].unicode_normalize(:nfkc).gsub(/[\p{M}ـ]/, "")
      spellings = raw.scan(/[[:alnum:]]+/)
      return if spellings.size > 12
      return unless spellings.all? { it.match?(/\A[\p{Arabic}&&\p{L}]+\z/) }
      return unless spellings.map { Faqieh::Library.normalize(it) } == words
      return if words.empty? || words.uniq.size != words.size

      if words.include?("لا")
        negation(words)
      elsif (words & LITERAL).empty?
        groups = spellings.zip(words).map do |spelling, word|
          forms = LOOKUP[spelling]
          next [word] unless forms && forms.size <= 5
          next [word] if words.one? && forms.include?("حج")
          forms
        end
        @highlights = groups.flatten
        # Two query terms must not collapse to a single new word.
        return if @highlights.uniq.size != @highlights.size || @highlights == words
        @expression = groups.map { |forms| alternatives(forms) }.join(" AND ")
      end
    end

    private

    def negation(words)
      index = words.index("لا")
      return unless VERBS.include?(words[index + 1]) && (words & LITERAL) == ["لا"]
      @verb = words[index + 1]
      @highlights = words
      terms = words.map { %("#{it}") }
      terms[index, 2] = alternatives(["ولا #{@verb}", "فلا #{@verb}"])
      @expression = terms.join(" AND ")
    end

    def alternatives(forms)
      return %("#{forms.first}") if forms.one?
      "(" + forms.map { %("#{it}") }.join(" OR ") + ")"
    end
  end
end
