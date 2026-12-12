# The MCP request id belongs to the transport. The operation token identifies
# the review across connections, including a retry after its target was deleted.
class Assistant::LedgerOperation < ApplicationRecord
  self.table_name = "assistant_ledger_operations"

  belongs_to :user
  belongs_to :family
  belongs_to :account

  REVIEW_LIFETIME = 15.minutes
  RECEIPT_LIFETIME = 30.days

  class << self
    def issue!(user:, tool:, params:, entry:, snapshot_digest:)
      token = SecureRandom.hex(32)
      create!(user: user, family: user.family, account_id: entry.account_id, parent_transaction_id: entry.entryable_id,
        tool: tool, token_digest: Digest::SHA256.hexdigest(token), request_digest: request_digest(params), snapshot_digest: snapshot_digest)
      token
    end

    def redeem(user:, tool:, params:)
      token = params["operation_token"]
      return invalid_review unless token.is_a?(String) && token.match?(/\A[0-9a-f]{64}\z/)

      transaction(requires_new: true) do
        operation = lock.find_by(user: user, family: user.family, token_digest: Digest::SHA256.hexdigest(token))
        next invalid_review unless operation && operation.writable_by?(user)
        unless operation.tool == tool && operation.request_digest == request_digest(params)
          next { success: false, error: "idempotency_conflict", message: "This token belongs to a different request. Preview the new request first." }
        end
        next operation.receipt if operation.completed_at?
        next invalid_review if operation.created_at <= REVIEW_LIFETIME.ago

        result = yield operation
        operation.update!(completed_at: Time.current) if result[:success]
        result
      end
    end

    def prune
      where(completed_at: nil, created_at: ...REVIEW_LIFETIME.ago).delete_all
      where(completed_at: ...RECEIPT_LIFETIME.ago).delete_all
    end

    private
      def invalid_review
        { success: false, error: "confirmation_required", message: "Request a new preview with confirmed false and obtain approval before retrying." }
      end

      # Database defaults, lookup results and JSON object key order can change
      # between deliveries. Only the supplied arguments identify the request.
      def request_digest(params)
        Digest::SHA256.hexdigest(JSON.generate(canonical(params.except("confirmed", "operation_token"))))
      end

      def canonical(value)
        case value
        when Hash then value.sort.to_h.transform_values { |v| canonical(v) }
        when Array then value.map { |v| canonical(v) }
        else value
        end
      end
  end

  def writable_by?(actor)
    accounts = actor.family.accounts.writable_by(actor)
    accounts = accounts.visible if tool.in?(%w[split_transaction unsplit_transaction])
    accounts.exists?(id: account_id)
  end

  def receipt
    {
      success: true, duplicate: true, changed: false, transaction: { id: parent_transaction_id },
      completed_at: completed_at.iso8601, message: "Already applied. This receipt does not describe the current ledger."
    }
  end
end
