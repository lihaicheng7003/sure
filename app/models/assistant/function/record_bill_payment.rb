class Assistant::Function::RecordBillPayment < Assistant::Function
  include Assistant::Function::BillsSupport

  class << self
    def name
      "record_bill_payment"
    end

    def description
      <<~INSTRUCTIONS
        Record a payment against a bill's open occurrence, or settle it in full.

        - Omit amount to settle the occurrence completely (the remainder is recorded
          as a manual payment with no transaction attached).
        - Pass amount for a partial payment; the occurrence stays open until payments
          cover the expected amount.
        - occurrence_due_on picks a specific open occurrence by its due date; omitted,
          the current (earliest open) occurrence is used. In chat that choice is
          kept for the whole user instruction. Name the date to pay another cycle.
        - Give each actual payment its own UUID, even for two identical payments
          on the same day. Reuse that UUID on every retry of the same payment.
        - Linking a payment to a specific bank transaction is not possible here: the
          app's matching engine and its review queue own that, so suggest the user
          confirms matches on the Bills page instead.

        Confirm with the user before recording anything.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[bill_id idempotency_key],
      properties: {
        bill_id: { type: "string", description: "The bill's id, exactly as returned by get_bills." },
        idempotency_key: { type: "string", description: "Stable UUID for this payment. Use distinct UUIDs for distinct payments." },
        occurrence_due_on: { type: "string", description: "Due date (YYYY-MM-DD) of the open occurrence to pay. Defaults to the current one." },
        amount: { type: "number", minimum: 0.01, description: "Partial payment magnitude. Omit to settle in full." },
        paid_on: { type: "string", description: "When it was paid, YYYY-MM-DD. Defaults to today." }
      }
    )
  end

  AMOUNT_HINT = "Check the occurrence's remaining amount via get_bill_details and retry once with a valid amount."

  def call(params = {})
    return recurring_disabled_result if recurring_disabled?

    series, error = find_writable_series(params["bill_id"])
    return error if error

    paid_on = parse_paid_on(params["paid_on"])
    return paid_on if paid_on.is_a?(Hash)

    amount = parse_amount(params["amount"]) unless params["amount"].nil?
    return amount if amount.is_a?(Hash)

    due_on = parse_due_on(params["occurrence_due_on"])
    return due_on if due_on.is_a?(Hash)

    key = params["idempotency_key"]&.to_s&.downcase
    unless valid_uuid?(key) || (key.nil? && source_message)
      return { error: "idempotency_key must be a UUID", hint: "Use one UUID per actual payment and reuse it on retries." }
    end

    # Keys are scoped to the payer across bills. The allocator separately
    # locks the occurrence to protect its balance against all other writers.
    user.with_lock("FOR NO KEY UPDATE", requires_new: true) { record_payment(series, due_on, paid_on, amount, key) }
  rescue RecurringTransaction::Allocator::OverAllocationError, ActiveRecord::RecordInvalid, ArgumentError => e
    {
      error: e.message,
      hint: "Check the occurrence's remaining amount via get_bill_details and retry once with a valid amount."
    }
  end

  private
    def record_payment(series, due_on, paid_on, amount, key)
      turn = RecurringPaymentReceipt.where(user: user).for_turn(series, source_message) if source_message
      pinned = turn&.default_for_turn&.first&.recurring_occurrence
      if key && (receipt = RecurringPaymentReceipt.find_by(user: user, idempotency_key: key))
        return replay(receipt, series, due_on, paid_on, amount, pinned)
      end

      current = pinned || series.current_occurrence
      payment_date = paid_on || source_message&.created_at&.to_date || Date.current

      # Older chat tool calls omit the business key. Within their instruction
      # treat equivalent amounts and full-settlement spellings as one payment.
      if turn
        candidates = due_on ? turn.where(due_on: due_on) : turn.default_for_turn
        candidates = candidates.where(paid_on: paid_on) if paid_on
        candidates = candidates.where(idempotency_key: nil) if key
        previous = amount ? candidates.find_by(amount: amount) : candidates.find_by(settled: true)
        if previous
          previous.update!(idempotency_key: key) if key
          return replay(previous, series, due_on, paid_on, amount, pinned)
        end
      end

      occurrence = due_on ? series.recurring_occurrences.open_status.find_by(due_on: due_on) : current
      return unavailable_occurrence(series, due_on) unless occurrence

      occurrence.with_lock do
        next unavailable_occurrence(series, occurrence.due_on) unless occurrence.scheduled?
        if !due_on && !amount && occurrence.derived_state == :upcoming
          next { error: "#{series.display_name} has nothing owed right now",
                 hint: "To pay ahead, set occurrence_due_on to #{occurrence.due_on.iso8601}." }
        end

        remaining = occurrence.remaining_amount
        next capacity_error(occurrence, amount) if amount && amount > remaining

        allocator = RecurringTransaction::Allocator.new(occurrence)
        receipt_id = SecureRandom.uuid
        if amount
          allocator.allocate!(amount: amount, paid_on: payment_date, source: "user_created", cap_at_remaining: true, allocation_id: receipt_id)
        else
          allocator.mark_paid!(paid_on: payment_date, allocation_id: receipt_id)
        end
        receipt = RecurringPaymentReceipt.create!(
          id: receipt_id, user: user, idempotency_key: key, recurring_occurrence: occurrence,
          due_on: occurrence.due_on, paid_on: payment_date, amount: amount || remaining, settled: occurrence.paid?
        )
        receipt.remember_for!(source_message, default_occurrence: occurrence == current)
        payment_receipt(series, receipt)
      end
    end

    def replay(receipt, series, due_on, paid_on, amount, pinned)
      unless receipt.matches?(series, due_on: due_on, paid_on: paid_on, amount: amount)
        return { error: "idempotency_conflict", hint: "This key belongs to a different payment. Check the original payment before proceeding." }
      end
      if receipt.amount.positive? && !receipt.recurring_occurrence.allocations.exists?(receipt.id)
        return { error: "The original payment was removed", hint: "Check the bill before recording a new payment." }
      end

      if source_message
        # Replaying a named advance payment leaves any earlier open cycle available.
        default_occurrence = if pinned
          pinned.id == receipt.recurring_occurrence_id
        else
          due_on.nil? || series.recurring_occurrences.open_status.where(due_on: ...due_on).none?
        end
        receipt.remember_for!(source_message, default_occurrence: default_occurrence)
      end
      result = payment_receipt(series, receipt).merge(duplicate: true)
      result[:hint] = "For another explicitly requested payment, use a distinct idempotency_key." unless receipt.idempotency_key
      result
    end

    def payment_receipt(series, receipt)
      occurrence = receipt.recurring_occurrence.reload
      { recorded: true, bill: series.display_name, payment_receipt_id: receipt.id,
        allocation_id: (receipt.id if receipt.amount.positive?),
        occurrence: serialize_occurrence(occurrence).merge(status: occurrence.status) }.compact
    end

    def unavailable_occurrence(series, due_on)
      if due_on
        {
          error: "No open occurrence of #{series.display_name} is due on #{due_on.iso8601}",
          hint: "Open due dates: #{open_due_dates(series)}. Verify the intended cycle before recording a payment."
        }
      else
        {
          error: "#{series.display_name} has no open occurrence to pay",
          hint: "Use get_bill_details to check the cycle before recording another payment."
        }
      end
    end

    # The receipt and allocation must preserve the same exact magnitude.
    def parse_amount(value)
      magnitude = begin
        BigDecimal(value.to_s)
      rescue ArgumentError
        nil
      end

      return { error: "amount is not a number", hint: AMOUNT_HINT } if magnitude.nil? || !magnitude.finite?
      return { error: "amount must be greater than zero", hint: AMOUNT_HINT } unless magnitude.positive?
      type = RecurringAllocation.type_for_attribute("allocated_amount")
      unless magnitude < 10**(type.precision - type.scale) && type.cast(magnitude) == magnitude
        return { error: "amount must fit the ledger precision", hint: AMOUNT_HINT }
      end

      magnitude
    end

    def capacity_error(occurrence, amount)
      {
        error: "#{Money.new(amount, occurrence.currency).format} is more than the " \
               "#{occurrence.remaining_amount_money.format} still owed on the cycle due " \
               "#{occurrence.due_on.iso8601}",
        hint: "Record at most the remaining amount. If this payment was already recorded, do not retry."
      }
    end

    def open_due_dates(series)
      dates = series.recurring_occurrences.open_status.order(:due_on).limit(6).pluck(:due_on)
      dates.any? ? dates.map(&:iso8601).join(", ") : "none"
    end

    def parse_due_on(value)
      Date.parse(value.to_s) if value.present?
    rescue Date::Error
      { error: "occurrence_due_on is not a valid date", hint: "Use YYYY-MM-DD." }
    end

    def parse_paid_on(value)
      return if value.blank?

      Date.parse(value.to_s)
    rescue Date::Error
      { error: "paid_on is not a valid date", hint: "Use YYYY-MM-DD." }
    end
end
