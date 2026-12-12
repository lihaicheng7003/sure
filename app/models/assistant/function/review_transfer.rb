# frozen_string_literal: true

# ReviewTransfer — confirms or rejects a pending auto-matched transfer, the
# same as the Confirm / Reject buttons on an "Auto-matched" transaction.
# Rejecting records the pairing so auto-match does not suggest it again.
class Assistant::Function::ReviewTransfer < Assistant::Function
  include Assistant::Function::TransferMatchSupport
  include Assistant::Function::RemovalReview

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

        Rejecting a transfer with fees or notes requires a preview with
        confirmed false and approval. External clients then resend the approved
        arguments with confirmed true and the operation_token from the preview.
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
        confirmed: Assistant::Function::SplitSupport::CONFIRMED,
        operation_token: Assistant::Function::LedgerApproval::OPERATION_TOKEN,
        dry_run: { type: "boolean", description: "Describe the review without making changes." },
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

    dry_run = ActiveModel::Type::Boolean.new.cast(params["dry_run"])
    rejecting = params["action"] == "reject"
    return error("invalid_arguments", "A review token only applies to rejection.") if !rejecting && params.key?("operation_token")

    with_removal_review(dry_run ? {} : params) do |operation, refresh|
      transfer = find_transfer(params["transfer_id"])
      next error("not_found", "No transfer between accounts you can write to.") unless transfer

      Entry::Removal.for_transfer(transfer, user:, both: true, editing: !rejecting, refresh:) do |plan|
        next error("not_pending", "The transfer is already confirmed.") if transfer.confirmed?
        next { success: true, dry_run: true, transfer: snapshot(transfer) } if dry_run

        if rejecting
          confirmation = review_unlink(params, operation, plan, reject: true)
          next confirmation if confirmation

          before = snapshot(transfer)
          plan.unlink!(reject: true)
          { success: true, action: "rejected", transfer: before }
        else
          confirm(transfer)
        end
      end
    end
  end

  private
    def confirm(transfer)
      transfer.confirm!
      { success: true, action: "confirmed", transfer: snapshot(transfer.reload).merge(status: transfer.status) }
    rescue ActiveRecord::RecordInvalid => e
      raise unless e.record == transfer
      error("invalid_transfer", e.record.errors.full_messages.to_sentence)
    end

    def snapshot(transfer)
      { transfer_id: transfer.id, outflow: serialize_transaction(transfer.outflow_transaction),
        inflow: serialize_transaction(transfer.inflow_transaction) }
    end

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
