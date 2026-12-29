require_relative "../../lib/faqieh/library"

module SearchTrial
  class Baseline < Faqieh::Search
    private def transcript_table = "search"
  end
end
