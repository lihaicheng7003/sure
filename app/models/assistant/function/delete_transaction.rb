# frozen_string_literal: true

# DeleteTransaction — a Sure Assistant MCP tool that permanently deletes a
# transaction, mirroring the native Api::V1::TransactionsController#destroy.
#
# ID contract: takes the SAME id that create_transaction returns, which is the
# Transaction UUID (serialize returns `id: transaction.id`). It resolves the
# Transaction, then destroys the Transaction's root ledger Entry — the exact
# record the native controller destroys — which cascades to the Transaction
# child via `delegated_type :entryable, dependent: :destroy`.
#
# Authorization: the *** endpoint enforces a single `read_write` OAuth scope
# for every tool, so this tool enforces the *write* gate itself by resolving
# only through accounts the user can write to (owner or full_control share),
# consistent with CreateTransaction. A read-only shared account, a cross-family
# id, or an unknown id all resolve to a safe `not_found` without leaking
# whether the record exists.

class Assistant::Function::DeleteTransaction < Assistant::Function
  include Assistant::Function::SplitSupport
  include Assistant::Function::RemovalReview

  class << self
    # The tool's stable name; this is the MCP function identifier callers use.
    def name
      "delete_transaction"
    end

    # Human/LLM-facing description of what the tool does and how to call it.
    def description
      <<~INSTRUCTIONS
        Permanently deletes a transaction from the ledger. This is destructive
        and irreversible: the transaction and its ledger entry are removed and
        the account balance is recalculated.

        In built-in chat, first call with confirmed false to display the proposed deletion.
        Sure executes the displayed deletion when the user confirms. External clients
        must preview with confirmed false, show the returned review and obtain explicit
        approval. Repeat the same arguments with confirmed true and the returned
        operation_token. Reuse that token on retries.

        Use get_transactions first to find the transaction id (the same id
        create_transaction returns). Optionally pass account_id as a guard so a
        mismatched id cannot delete the wrong record.

        It deletes the transaction's root ledger entry, which cascades to the
        transaction. It will not delete a split child transaction individually —
        delete the split parent instead. It will not delete a split while a part
        of it is linked as a transfer; that transfer must be removed first.
      INSTRUCTIONS
    end
  end

  def params_schema
    build_schema(
      required: %w[id confirmed],
      properties: {
        id: {
          type: "string",
          description: "Transaction ID from get_transactions (the same ID create_transaction returns)."
        },
        confirmed: Assistant::Function::SplitSupport::CONFIRMED,
        operation_token: Assistant::Function::LedgerReview::OPERATION_TOKEN,
        account_id: {
          type: "string",
          description: "Optional guard. If provided, the transaction must also belong to this writable account; a mismatch returns not_found."
        }
      }
    )
  end

  def call(params = {})
    with_removal_review(params) do |operation, refresh|
      entry = find_transaction(params["id"], params["account_id"])&.entry
      next unavailable unless entry
      next error("split_child", "Split child transactions cannot be deleted individually. Delete the split parent instead.") if entry.split_child?

      Entry::Removal.for_entry(entry, user:, refresh:) do |plan|
        target = plan.roots.sole
        next unavailable unless target.entryable_id == entry.entryable_id && target.account_id == entry.account_id

        confirmation = ledger_confirmation(params, operation, target, plan.review.digest(name)) do
          details = target_details(target.transaction)
          details[:unlink] = I18n.t("ledger_removal.delete_leg") if plan.pairs.any?
          children = split_children(target)
          details[:removed_parts] = split_review_lines(children.map { |child| serialize_split_child(child) }) if children.any?
          details.merge(plan.review.details)
        end
        next confirmation if confirmation

        snapshot = serialize(target.transaction, target)
        plan.destroy_entries!
        { success: true, deleted: true, transaction: snapshot,
          message: "Deleted #{snapshot[:name]} (#{snapshot[:amount_formatted]} on #{snapshot[:date]})." }
      end
    end
  end

  private
    # Resolve a Transaction by id, scoped to accounts the user can WRITE to
    # (owner or full_control share) — the same write gate CreateTransaction
    # uses. `merge(Account.writable_by(user))` is the native set_transaction
    # pattern (which uses accessible_by) tightened to the write set, so a
    # read-only shared account simply yields nil -> not_found. An optional
    # account_id narrows the query so a mismatched id cannot delete the wrong
    # record. Returns nil if the id is not a valid UUID or is not found.
    def find_transaction(id, account_id)
      return nil unless valid_uuid?(id)

      query = family.transactions
        .joins(entry: :account)
        .merge(Account.writable_by(user))

      if account_id.present?
        return nil unless valid_uuid?(account_id)

        query = query.where(entries: { account_id: account_id })
      end

      query.find_by(id: id)
    end

    # Shape a Transaction (and its root entry) into the result hash returned to
    # the caller. Called BEFORE destruction so the response carries a complete
    # snapshot of what was deleted.
    def serialize(transaction, entry)
      {
        id: transaction.id,
        entry_id: entry.id,
        account_id: entry.account_id,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.to_s,
        amount_formatted: format_money(entry),
        currency: entry.currency,
        type: entry.classification
      }
    end

    # Human-formatted money string for the entry's amount and currency, with a
    # plain "amount currency" fallback if formatting fails.
    def format_money(entry)
      entry.amount_money.format
    rescue StandardError
      "#{entry.amount} #{entry.currency}"
    end
end
