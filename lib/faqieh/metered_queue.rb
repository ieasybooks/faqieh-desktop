module Faqieh
  # Approval belongs to one resumption of an existing queue. Navigation can
  # dismiss the UI, but only a new connection or library can reset the decision.
  class MeteredQueue
    attr_reader :approval, :metered

    def connect(queue, cost, reconnect: false)
      changed = !cost.nil? && @metered != cost
      @metered = cost unless cost.nil?
      return unless reconnect || changed || !@queue.equal?(queue)
      @queue = queue
      @declined = false
      @approval = @metered && eligible? ? SecureRandom.hex(12) : nil
    end

    def respond(id, approved)
      return unless id && id == @approval
      @declined = !approved
      @approval = nil if approved
    end

    def reconcile
      @approval = nil if @approval && !eligible?
    end

    def prompt? = !!@approval && !@declined

    private

    def eligible? = !@queue.library.read_only? && @queue.pending?
  end
end
