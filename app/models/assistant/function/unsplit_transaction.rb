# frozen_string_literal: true

class Assistant::Function::UnsplitTransaction < Assistant::Function
  include Assistant::Function::SplitSupport

  class << self
    def name
      "unsplit_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Undoes a split made with split_transaction or the app's split editor:
        deletes the parts and restores the original transaction so it counts
        in budgets and reports again.

        Pass the id of the original or of any of its parts.

        In built-in chat, call with confirmed false and wait for the user to approve
        the proposed change. External clients must first call with confirmed false,
        show the returned review, then after approval repeat the same arguments
        with confirmed true and the returned operation_token. Reuse it on retries.
      INSTRUCTIONS
    end
  end

  def params_schema
    build_schema(
      required: %w[id confirmed],
      properties: {
        confirmed: Assistant::Function::SplitSupport::CONFIRMED,
        operation_token: Assistant::Function::LedgerReview::OPERATION_TOKEN,
        id: {
          type: "string",
          description: "Transaction ID from get_transactions"
        }
      }
    )
  end

  private
    def apply_review(params, operation, transaction, entry)
      return error("not_split", "Transaction is not split.") unless entry.split_parent?

      reviewed_change(params, operation, transaction, entry) do
        next error("not_split", "Transaction is not split.") unless entry.unsplit_once!

        { success: true, transaction: serialize_split(entry.reload), message: "Transaction '#{entry.name}' is no longer split." }
      end
    end
end
