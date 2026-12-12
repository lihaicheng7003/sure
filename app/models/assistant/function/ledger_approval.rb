# Only the built-in chat has a source message. External callers redeem a
# single-use review token, or receive the receipt from a previous attempt.
module Assistant::Function::LedgerApproval
  include Assistant::TransactionConfirmation

  OPERATION_TOKEN = {
    type: "string",
    description: "External clients only. Reuse the operation_token from the approved preview, including on retries."
  }.freeze

  private
    def with_operation(params, &block)
      if !source_message && params["confirmed"] == true && params.key?("operation_token")
        Assistant::LedgerOperation.redeem(user: user, tool: name, params: params, &block)
      else
        yield nil
      end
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
end
