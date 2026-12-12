# frozen_string_literal: true

# UnmatchTransfer — unlinks a transfer between two of the family's
# transactions, confirmed or pending, so a wrong match can be undone (e.g. a
# card payment paired with the account that funded it rather than the one that
# paid it). Both transactions stay in the ledger; a confirmed transfer's
# become standard transactions again (a pending match never changed their
# kinds, so those stay). Balances don't change.
#
# By default it rejects the pairing (Transfer#reject!, the Reject button), so
# auto-match won't suggest it again. reject: false only unlinks
# (Transfer#destroy!).
#
# Transfer fee transactions belong to the transfer and are deleted with it, as
# in the UI; the result lists them and the affected accounts are resynced.
class Assistant::Function::UnmatchTransfer < Assistant::Function
  include Assistant::Function::TransferSupport
  include Assistant::Function::RemovalReview

  class << self
    def name
      "unmatch_transfer"
    end

    def description
      <<~INSTRUCTIONS
        Unlinks a transfer (or a credit card or loan payment) between two of
        the user's accounts, so its two transactions count as ordinary income
        and spending again. Use it to undo a wrong match: the transactions are
        kept, and can then be matched with the right counterparts.

        Pass the id of either transaction in the transfer (get_transactions
        marks them is_transfer), or the transfer_id. Works on confirmed and
        pending transfers. Both accounts must be writable.

        By default the pairing is also recorded as rejected, so Sure's
        auto-match won't suggest it again; pass reject: false to only unlink.
        If fees or notes will be removed, preview with confirmed false and
        wait for user approval. External clients then repeat the approved
        arguments with confirmed true and operation_token. A dry_run is
        read-only and never authorizes a write.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        transaction_id: {
          type: "string",
          description: "ID of either transaction in the transfer, from get_transactions. Omit when passing transfer_id."
        },
        transfer_id: {
          type: "string",
          description: "Transfer ID. Omit when passing transaction_id."
        },
        reject: {
          type: "boolean",
          description: "Also stop auto-match from suggesting this pairing again. Defaults to true."
        },
        confirmed: Assistant::Function::SplitSupport::CONFIRMED,
        operation_token: Assistant::Function::LedgerApproval::OPERATION_TOKEN,
        dry_run: {
          type: "boolean",
          description: "Describe the change without making it. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    reject = params["reject"].nil? || ActiveModel::Type::Boolean.new.cast(params["reject"])
    dry_run = ActiveModel::Type::Boolean.new.cast(params["dry_run"])
    with_removal_review(dry_run ? {} : params) do |operation, refresh|
      unlink(params, operation, refresh, reject:, dry_run:)
    end
  end

  private
    def unlink(params, operation, refresh, reject:, dry_run:)
      transfer = lookup_transfer(params)
      return transfer if transfer.is_a?(Hash)

      Entry::Removal.for_transfer(transfer, user:, both: true, refresh:) do |plan|
        if params["transaction_id"].present? && !transfer.leg_ids.include?(params["transaction_id"].downcase)
          next error("not_found", "The transaction no longer belongs to this transfer.")
        end
        if dry_run
          snapshot = serialize_transfer(transfer)
          next { success: true, dry_run: true, reject:, transfer: snapshot, message: "Would unlink #{snapshot[:name]}." }
        end
        confirmation = review_unlink(params, operation, plan, reject:)
        next confirmation if confirmation

        snapshot = serialize_transfer(transfer)
        plan.unlink!(reject:)
        unlink_result(snapshot, reject)
      end
    end

    def unlink_result(snapshot, reject)
      # A pending match never changed the kinds, so report what they are now.
      kinds = Transaction.where(id: [ snapshot[:outflow][:id], snapshot[:inflow][:id] ]).pluck(:id, :kind).to_h
      snapshot[:outflow][:kind_after] = kinds[snapshot[:outflow][:id]]
      snapshot[:inflow][:kind_after] = kinds[snapshot[:inflow][:id]]

      {
        success: true,
        unmatched: true,
        rejected: reject,
        transfer: snapshot,
        message: "Unlinked #{snapshot[:name]}. Outflow kind is now #{snapshot[:outflow][:kind_after]}, inflow kind #{snapshot[:inflow][:kind_after]}."
      }
    end

    def serialize_transfer(transfer)
      {
        id: transfer.id,
        name: transfer.name,
        status: transfer.status,
        outflow: serialize_transaction(transfer.outflow_transaction),
        inflow: serialize_transaction(transfer.inflow_transaction),
        deleted_fee_transactions: transfer.fee_transactions.map { |t| serialize_transaction(t) }
      }
    end

    def serialize_transaction(transaction)
      entry = transaction.entry
      {
        id: transaction.id,
        account_id: entry.account_id,
        account: entry.account.name,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.abs.to_s,
        amount_formatted: entry.amount_money.abs.format,
        currency: entry.currency,
        kind: transaction.kind
      }
    end
end
