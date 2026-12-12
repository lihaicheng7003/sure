class AssistantMessage < Message
  ConcurrentDelivery = Class.new(StandardError)

  belongs_to :reply_to, class_name: "UserMessage", optional: true
  validates :ai_model, presence: true

  def role
    "assistant"
  end

  # Correlate stored round metadata with its local tool calls. Older replies
  # can have calls without round metadata, including partially recorded rounds.
  def each_tool_round
    calls = tool_calls.sort_by { |call| [ call.created_at, call.id ] }.index_by(&:provider_call_id)
    tool_call_rounds.each do |round|
      yield round, Array(round["call_ids"]).filter_map { |id| calls.delete(id) }
    end
    calls.each_value { |call| yield({}, [ call ]) }
  end

  def started! = record_activity!

  def started? = updated_at.present? && updated_at > created_at

  # The time one of its requests waited for its model host isn't the reply's, so the watchdog's time
  # starts that much later.
  def waited!(seconds)
    return unless persisted? && seconds.positive?

    # A stale worker must not move a completed reply's confirmation timestamp.
    self.class.pending.where(id: id, updated_at: updated_at).update_all(updated_at: updated_at + seconds)
  end

  # What its requests are known by at a local model host's gate: one chat can have two replies at once.
  def gate_id = "reply:#{id}"

  def record_activity!
    with_active_response { }
  end

  # A session lock survives individual tool transactions and is released if
  # the worker disconnects. Streaming commits remain visible to the browser.
  def with_delivery
    held = ActiveSupport::IsolatedExecutionState[:assistant_deliveries] ||= Set.new
    return if held.include?(id) # PostgreSQL session locks are reentrant.

    key = Digest::SHA256.digest("assistant_delivery:#{id}").unpack1("q>")
    self.class.with_connection do |connection|
      next unless connection.get_advisory_lock(key)

      held.add(id)
      begin
        yield
      ensure
        held.delete(id)
        connection.release_advisory_lock(key)
      end
    end
  end

  def prepare_delivery!
    with_active_response do
      if tool_calls.any?
        next false if restore_write_receipt!
        proposals = Assistant::TransactionConfirmation.proposals(tool_calls)
        if proposals.any?
          update!(status: :complete, provider_id: nil, content: Assistant::TransactionConfirmation.review(proposals))
          next false
        end
        tool_calls.destroy_all
      end

      # A fresh generation starts at the user prompt, so it cannot continue
      # the abandoned draft or use its previous read results.
      if content.present? || tool_call_rounds.present? || provider_id.present?
        update!(content: "", tool_call_rounds: [], provider_id: nil)
      end
      true
    end
  end

  # A tool round commits its writes and their receipts under the same lock
  # the watchdog uses to expire the bubble. Network calls run outside it.
  def with_active_response(expected_calls: nil)
    with_lock do
      raise Chat::ResponseCancelled unless pending?
      verify_tool_count!(expected_calls)
      result = yield
      touch if persisted? && pending? && !saved_change_to_updated_at?
      result
    end
  rescue ActiveRecord::RecordNotFound
    raise Chat::ResponseCancelled
  end

  def discard_partial_response!
    return unless persisted?

    with_active_response do
      content.blank? ? destroy! : update!(status: :failed)
    end
  rescue Chat::ResponseCancelled
    false
  end

  def restore_write_receipt!(include_failed: false)
    return unless persisted?

    with_lock do
      next unless pending? || (include_failed && failed?)

      calls = tool_calls.to_a
      writes = Assistant::WriteReceipt.for_calls(calls)
      next if writes.empty?

      approved = Assistant::TransactionConfirmation.approved_calls(reply_to, chat.user)
      missing = Assistant::TransactionConfirmation.unverified_reviews(approved, calls)
      receipt = write_receipt_text(calls, writes: writes, recovered: true, missing: missing)
      draft = content.presence if approved.empty?
      update!(status: :complete, provider_id: nil, content: [ draft, receipt ].compact.join("\n\n"))
      writes
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def write_receipt_text(calls, writes: nil, recovered: false, missing: [])
    writes ||= Assistant::WriteReceipt.for_calls(calls)
    I18n.with_locale(chat.user.locale.presence || I18n.default_locale) do
      parts = []
      if writes.any?
        parts << I18n.t("chat.write_recovery.completed", count: writes.size)
        parts << writes.map { |write| "- #{write.label}" }.join("\n")
      end
      failures = calls.filter_map { |call| Assistant::WriteReceipt.failed_attempt(call) }
      if failures.any?
        parts << I18n.t("chat.write_recovery.failed_attempts")
        parts << failures.map { |failure| "- #{failure}" }.join("\n")
      end
      if recovered
        parts << I18n.t("chat.write_recovery.provider_summary_failed")
        parts.concat([ I18n.t("chat.write_recovery.unverified"), *missing ]) if missing.any?
      end
      proposals = Assistant::TransactionConfirmation.proposals(calls)
      parts << Assistant::TransactionConfirmation.review(proposals) if proposals.any?
      parts.join("\n\n")
    end
  end

  def append_text!(text, expected_calls: nil)
    observed_at, prefix = updated_at, content
    with_active_response do
      if expected_calls && observed_at != updated_at
        raise ConcurrentDelivery if prefix != content
        verify_tool_count!(expected_calls)
      end
      update!(content: content.to_s + text)
    end
  rescue Chat::ResponseCancelled
    false
  end

  # Publish the final text, provider cursor and status together.
  def complete_response!(expected_calls: nil, **attributes)
    with_active_response(expected_calls: expected_calls) { update!(**attributes, status: :complete) }
  end

  private
    # Two deliveries can both be waiting on the model when one commits a tool
    # round. A stale delivery must not execute another write or finish its reply.
    def verify_tool_count!(expected)
      raise ConcurrentDelivery if expected && tool_calls.count != expected
    end
end
