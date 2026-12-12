module Assistant::Function::RemovalReview
  include Assistant::Function::LedgerApproval

  private
    def with_removal_review(params)
      refresh = Entry::BalanceRefresh.new
      result = with_operation(params) { |operation| yield operation, refresh }
      if refresh.failed?
        result[:warning] = "Saved, but a balance update could not be enqueued. Balances will recalculate on the next sync."
      end
      result
    rescue Entry::Removal::Forbidden, Transfer::Removed, ActiveRecord::RecordNotFound
      error("not_found", "Record not found in accounts you can write to.")
    rescue Entry::SplitPartTransferredError => e
      error("split_part_transferred", e.message)
    rescue Entry::Removal::Conflict, ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
      error("transfer_conflict", "Review related transfers and split items before trying again.")
    rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordInvalid
      error("delete_aborted", "The change was aborted by a record constraint.")
    end

    def review_unlink(params, operation, plan, reject:)
      # Legacy calls without review arguments remain immediate only for
      # lossless unlinks. Never downgrade an approval after the fees disappear.
      transfer = plan.pairs.sole
      return if plan.fees.empty? && transfer.notes.to_s.empty? && !params.key?("confirmed") && !params.key?("operation_token")

      entry = transfer.outflow_transaction.entry
      digest = plan.review.digest(name, reject:)
      ledger_confirmation(params, operation, entry, digest) do
        target_details(transfer.outflow_transaction).merge(
          counterpart: transfer.inflow_transaction.entry.account.name,
          unlink: I18n.t("chat.transaction_confirmation.keep_both"),
          reject: I18n.t("chat.transaction_confirmation.#{reject ? 'enabled' : 'disabled'}")
        ).merge(plan.review.details)
      end
    end
end
