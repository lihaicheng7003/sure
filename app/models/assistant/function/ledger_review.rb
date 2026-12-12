# Shared by split, replacement, undo and deletion. Only the built-in assistant
# has a source message. External callers need the token from a prior review.
module Assistant::Function::LedgerReview
  include Assistant::TransactionConfirmation

  OPERATION_TOKEN = {
    type: "string",
    description: "External clients only. Reuse the operation_token from the approved preview, including on retries."
  }.freeze

  def strict_mode?
    false
  end

  def call(params = {})
    changed_entry = nil
    result = with_operation(params) do |operation|
      entry = review_entry(params)
      next entry if entry.is_a?(Hash)

      entry.with_locked_split(deleting: name == "delete_transaction") do |transaction|
        next unavailable unless transaction && writable_accounts.exists?(id: entry.account_id)

        outcome = apply_review(params, operation, transaction, entry)
        changed_entry = entry if outcome[:success] && outcome[:changed] != false
        outcome
      end
    end
    sync_after_change(changed_entry, result) if changed_entry
    result
  rescue Entry::SplitPartTransferredError => e
    error("split_part_transferred", e.message)
  rescue ActiveRecord::RecordNotFound
    unavailable
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record&.errors&.full_messages.presence&.join("; ") || e.message)
  rescue ActiveRecord::RecordNotDestroyed
    error("delete_aborted", "Deletion was aborted by a record constraint; the transaction was not deleted.")
  end

  private
    def with_operation(params, &block)
      if !source_message && params["confirmed"] == true && params.key?("operation_token")
        Assistant::LedgerOperation.redeem(user: user, tool: name, params: params, &block)
      else
        yield nil
      end
    end

    def writable_accounts
      accounts = family.accounts.writable_by(user)
      name == "delete_transaction" ? accounts : accounts.visible
    end

    def unavailable
      error("not_found", "Transaction not found in an account you can write to.")
    end

    def reviewed_change(params, operation, transaction, entry, splits: nil)
      children = split_children(entry)
      previous = children.map { |child| serialize_split_child(child) }
      proposed = split_details(splits, transaction) if splits
      target = target_details(transaction)
      records = [ transaction, *children ]
      affected = name == "delete_transaction" ? records : children
      ids = records.map(&:id)
      attachments = ActiveStorage::Attachment.where(record_type: "Transaction", record_id: ids, name: "attachments")
        .order(:id).lock.pluck(:record_id, :id, :blob_id)
      transfers = Transfer.involving(ids).order(:id).pluck(:id, :status, :updated_at)
      digest = transaction_digest([ "ledger-v2", name, target, records.map { |record| record_version(record) },
        attachments, transfers, previous, splits, proposed ])

      confirmation = ledger_confirmation(params, operation, entry, digest) do
        details = target.dup
        details[:removed_parts] = split_review_lines(previous) if previous.any?
        details[:new_parts] = split_review_lines(proposed) if proposed
        notes_count = affected.count { |record| record.entry.notes.present? }
        removed_ids = affected.map(&:id).to_set
        attachment_count = attachments.count { |record_id, _, _| removed_ids.include?(record_id) }
        details[:removed_notes] = notes_count if notes_count.positive?
        details[:removed_attachments] = attachment_count if attachment_count.positive?
        details
      end
      return confirmation if confirmation

      if splits && same_split?(previous, splits, transaction.merchant_id)
        return { success: true, duplicate: true, changed: false, transaction: serialize_split(entry) }
      end

      yield
    end

    def record_version(transaction)
      entry = transaction.entry
      [ transaction.id, entry.id, entry.updated_at.iso8601(6), transaction.updated_at.iso8601(6),
        entry.excluded?, entry.notes, transaction.kind, transaction.category_id, transaction.merchant_id,
        transaction.tags.map(&:id).sort ]
    end

    def ledger_confirmation(params, operation, entry, digest, &details)
      if source_message
        confirmation = transaction_confirmation(params, digest, &details)
        if confirmation && context[:approved_calls].present?
          proposal = confirmation.fetch(:transaction_proposal)
          warning = I18n.t("chat.transaction_confirmation.changed", locale: user.locale.presence || I18n.default_locale)
          proposal[:review] = [ warning, proposal[:review] ].join("\n\n")
        end
        return confirmation
      end

      if operation
        return if operation.parent_transaction_id == entry.entryable_id && operation.account_id == entry.account_id && operation.snapshot_digest == digest

        return error("stale_review", "The transaction has changed. Request a new preview and obtain approval again.")
      end

      result = error("confirmation_required", "Preview with confirmed false, then send the approved arguments with confirmed true and the operation_token.")
      return result unless params["confirmed"] == false

      token = Assistant::LedgerOperation.issue!(user: user, tool: name, params: params, entry: entry, snapshot_digest: digest)
      result.merge(review: confirmation_review(&details), operation_token: token)
    end

    def sync_after_change(entry, result)
      entry.sync_account_later
    rescue StandardError => e
      result[:warning] = "The change was saved, but the account sync could not be enqueued (#{e.class}). Balances will recalculate on the next sync."
    end
end
