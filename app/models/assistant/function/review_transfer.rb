# frozen_string_literal: true

# ReviewTransfer — confirms or rejects a pending auto-matched transfer, the
# same as the Confirm / Reject buttons on an "Auto-matched" transaction.
# Rejecting records the pairing so auto-match does not suggest it again.
class Assistant::Function::ReviewTransfer < Assistant::Function
  include Assistant::Function::TransferMatchSupport

  ACTIONS = %w[confirm reject].freeze

  class << self
    def name
      "review_transfer"
    end

    def description
      <<~INSTRUCTIONS
        Confirms or rejects a suggested transfer (status "pending") or a transfer
        flagged after a bank correction (status "needs_review").

        confirm keeps the match. reject unlinks the two transactions and stops
        auto-match from suggesting that pairing again.

        Both accounts must be writable. Confirmation checks the current amounts and dates.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[transfer_id action],
      properties: {
        transfer_id: {
          type: "string",
          description: "Transfer ID from get_transfer_match_candidates."
        },
        action: {
          type: "string",
          enum: ACTIONS,
          description: "confirm or reject."
        }
      }
    )
  end

  def call(params = {})
    return error("invalid_arguments", "action must be one of: #{ACTIONS.join(", ")}.") unless ACTIONS.include?(params["action"])

    transfer = find_transfer(params["transfer_id"])
    return error("not_found", "No transfer with id '#{params["transfer_id"]}' between accounts you can write to.") unless transfer
    return error("not_pending", "The transfer is already confirmed.") if transfer.confirmed?

    snapshot = {
      transfer_id: transfer.id,
      outflow: serialize_transaction(transfer.outflow_transaction),
      inflow: serialize_transaction(transfer.inflow_transaction)
    }

    # Lock and recheck, so of two concurrent reviews only the first one acts:
    # otherwise a reject could destroy a transfer another call just confirmed.
    reviewed = transfer.with_lock do
      next false if transfer.confirmed?

      params["action"] == "confirm" ? transfer.confirm! : transfer.reject!
      true
    end
    return error("not_pending", "The transfer was reviewed by another request; it is no longer pending.") unless reviewed

    if params["action"] == "confirm"
      # confirm! sets the kinds, so report the transactions as they are now.
      confirmed = {
        transfer_id: transfer.id,
        outflow: serialize_transaction(transfer.outflow_transaction.reload),
        inflow: serialize_transaction(transfer.inflow_transaction.reload),
        status: transfer.status
      }
      { success: true, action: "confirmed", transfer: confirmed }
    else
      { success: true, action: "rejected", transfer: snapshot }
    end
  rescue ActiveRecord::RecordInvalid => e
    raise unless e.record == transfer
    error("invalid_transfer", e.record.errors.full_messages.to_sentence)
  end

  private
    def find_transfer(id)
      return nil unless valid_uuid?(id)

      writable_transaction_ids = family.transactions
        .joins(entry: :account)
        .merge(Account.writable_by(user))
        .select(:id)

      Transfer
        .where(inflow_transaction_id: writable_transaction_ids)
        .where(outflow_transaction_id: writable_transaction_ids)
        .find_by(id: id)
    end
end
