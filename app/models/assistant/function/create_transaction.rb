class Assistant::Function::CreateTransaction < Assistant::Function
  include Assistant::TransactionConfirmation

  NATURES = %w[income expense inflow outflow].freeze

  class << self
    def name
      "create_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Creates one transaction in an account the user can write to.

        In built-in chat, call with confirmed false for each proposed transaction.
        Sure applies the displayed list when the user confirms. External clients
        must present the same details before submitting them with confirmed true.

        Use get_accounts first to obtain the account id. Use get_categories,
        get_merchants, and get_tags before referencing their ids. The amount must be
        a positive magnitude in the account's own currency; nature determines the
        stored sign. This tool creates ordinary income and expense transactions, not
        transfers, trades, valuations, split transactions, or pending transactions.

        Generate a fresh UUID for idempotency_key for each proposal and reuse that
        same UUID only when retrying the same transaction. Never reuse it for a
        different transaction. If the source supplies an external record ID,
        include external_id and its source label on the original call and retries.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[account_id date amount nature name confirmed idempotency_key],
      properties: {
        account_id: {
          type: "string",
          description: "Writable account UUID from get_accounts."
        },
        date: {
          type: "string",
          description: "Transaction date in ISO 8601 format (YYYY-MM-DD)."
        },
        amount: {
          type: "number",
          exclusiveMinimum: 0,
          description: "Positive amount magnitude in the account's own currency."
        },
        nature: {
          type: "string",
          enum: NATURES,
          description: "income/inflow stores a negative amount; expense/outflow stores a positive amount."
        },
        name: {
          type: "string",
          description: "Transaction name or description."
        },
        notes: {
          type: [ "string", "null" ],
          description: "Optional transaction notes."
        },
        category_id: {
          type: [ "string", "null" ],
          description: "Optional category UUID from get_categories."
        },
        merchant_id: {
          type: [ "string", "null" ],
          description: "Optional merchant UUID from get_merchants."
        },
        tag_ids: {
          type: "array",
          items: { type: "string" },
          description: "Optional tag UUIDs from get_tags."
        },
        confirmed: {
          type: "boolean",
          description: "Must be true only after the user explicitly confirms the displayed transaction details."
        },
        idempotency_key: {
          type: "string",
          description: "Fresh UUID for this confirmed transaction; reuse only for an identical retry."
        },
        external_id: {
          type: "string",
          description: "Optional stable record ID from a statement or another source."
        },
        source: {
          type: "string",
          description: "Source label for external_id. Defaults to mcp."
        }
      }
    )
  end

  def call(params = {})
    account_id = params["account_id"].to_s
    return error("invalid_account_id", "account_id must be a UUID from get_accounts.") unless valid_uuid?(account_id)

    account = family.accounts.writable_by(user).find_by(id: account_id)
    return error("account_not_found", "No account found with that ID that this user can write to.") unless account

    idempotency_key = params["idempotency_key"].to_s.downcase
    return error("invalid_idempotency_key", "idempotency_key must be a UUID.") unless source_message || valid_uuid?(idempotency_key)

    attributes = resolved_attributes(params)
    return attributes if error_response?(attributes)

    digest = transaction_digest([
      account.id, account.currency, attributes[:date].iso8601, attributes[:amount].to_s("F"), attributes[:name],
      params["notes"].to_s, attributes[:category]&.id, attributes[:merchant]&.id, attributes[:tag_ids],
      attributes[:source], attributes[:external_id]
    ])
    confirmation = transaction_confirmation(params, digest) do
      {
        account: "#{account.name} (#{account.id})", date: attributes[:date].iso8601, name: attributes[:name],
        amount: attributes[:amount].abs.to_s("F"), currency: account.currency,
        nature: attributes[:amount].negative? ? "income" : "expense", notes: params["notes"] == "" ? nil : params["notes"],
        category: attributes[:category]&.name, merchant: attributes[:merchant]&.name,
        tags: family.tags.where(id: attributes[:tag_ids]).order(:name).pluck(:name),
        source: attributes[:source], external_id: attributes[:external_id]
      }.compact
    end
    return confirmation if confirmation

    if source_message
      idempotency_key = Assistant::TransactionConfirmation.request_key(@approved_call) || @approved_call.id
    end
    existing_entry = find_idempotent_entry(account, idempotency_key)
    existing_entry ||= legacy_confirmation_entry(account, digest) if source_message
    existing_entry ||= historical_chat_entry(account, idempotency_key)
    if existing_entry
      return existing_result(existing_entry, attributes, params, digest)
    end

    transaction = Transaction.new(
      extra: { "assistant_create_request_digest" => digest },
      category: attributes[:category],
      merchant: attributes[:merchant]
    )
    transaction.tag_ids = attributes[:tag_ids]

    entry = account.entries.new(
      name: attributes[:name],
      date: attributes[:date],
      amount: attributes[:amount],
      currency: account.currency,
      notes: params["notes"],
      idempotency_key: idempotency_key,
      external_id: attributes[:external_id],
      source: attributes[:source],
      entryable: transaction
    )

    Entry.transaction(requires_new: true) do
      entry.save!
      entry.lock_saved_attributes!
      entry.mark_user_modified!
      transaction.lock_attr!(:tag_ids) if transaction.tags.any?
    end

    result = success_result(transaction.reload, duplicate: false)
    begin
      entry.sync_account_later
    rescue StandardError => e
      result[:warning] = "Transaction created, but the account sync could not be enqueued (#{e.class})."
    end
    entry.apply_immediate_rules_later
    result
  rescue ActiveRecord::RecordNotUnique
    existing_entry = account&.entries&.find_by(idempotency_key: idempotency_key)
    return existing_result(existing_entry, attributes, params, digest) if existing_entry

    if attributes[:external_id] && account.entries.exists?(attributes.slice(:source, :external_id))
      return error("idempotency_conflict", "This external record already exists under another key.")
    end
    raise
  rescue ActiveRecord::RecordInvalid => e
    if e.record.errors.of_kind?(:external_id, :taken)
      existing_entry = account.entries.find_by(idempotency_key: idempotency_key)
      return existing_result(existing_entry, attributes, params, digest) if existing_entry
      return error("idempotency_conflict", "This external record already exists under another key.")
    end
    error("validation_failed", e.record.errors.full_messages.join("; "))
  end

  private
    def resolved_attributes(params)
      name = params["name"].to_s.strip
      return error("name_required", "Provide a transaction name.") if name.blank?

      date = parse_date(params["date"])
      return error("invalid_date", "date must be an ISO 8601 date (YYYY-MM-DD).") unless date

      amount = parse_amount(params["amount"])
      return error("invalid_amount", "amount must be positive and fit the ledger precision.") unless amount

      nature = params["nature"].to_s.downcase
      return error("invalid_nature", "nature must be one of: #{NATURES.join(', ')}.") unless nature.in?(NATURES)

      category = resolve_category(params["category_id"])
      return category if error_response?(category)

      merchant = resolve_merchant(params["merchant_id"])
      return merchant if error_response?(merchant)

      tag_ids = Array(params["tag_ids"]).map { |id| id.to_s.downcase }.compact_blank.uniq.sort
      return error("invalid_tags", "One or more tag_ids do not belong to the user's family.") unless valid_tag_ids?(tag_ids)

      external_id = params["external_id"].to_s.strip.presence
      {
        name: name,
        date: date,
        amount: nature.in?(%w[income inflow]) ? -amount : amount,
        category: category,
        merchant: merchant,
        tag_ids: tag_ids,
        external_id: external_id,
        source: external_id && (params["source"].to_s.strip.presence || "mcp")
      }
    end

    def parse_date(value)
      return nil if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      nil
    end

    def parse_amount(value)
      return nil if value.nil? || value.to_s.strip.empty?

      amount = BigDecimal(value.to_s)
      return unless amount.finite? && amount.positive?

      type = Entry.type_for_attribute("amount")
      amount if amount < 10**(type.precision - type.scale) && type.cast(amount) == amount
    rescue ArgumentError, TypeError
      nil
    end

    def resolve_category(value)
      return nil if value.nil? || value == ""
      return error("invalid_category", "category_id must be a UUID from get_categories.") unless valid_uuid?(value)

      family.categories.find_by(id: value) || error("invalid_category", "category_id does not belong to the user's family.")
    end

    def resolve_merchant(value)
      return nil if value.nil? || value == ""
      return error("invalid_merchant", "merchant_id must be a UUID from get_merchants.") unless valid_uuid?(value)

      family.available_merchants_for(user).find_by(id: value) ||
        error("invalid_merchant", "merchant_id is not available to the user's family.")
    end

    def valid_tag_ids?(tag_ids)
      tag_ids.all? { |id| valid_uuid?(id) } && family.tags.where(id: tag_ids).count == tag_ids.size
    end

    def find_idempotent_entry(account, key)
      account.entries.find_by(idempotency_key: key) ||
        account.entries.where.not(idempotency_key: nil).where("LOWER(idempotency_key) = ?", key).first
    end

    # Old chat entries used a proposal or confirmation ID. A retained tool
    # receipt ties the original client key to that ledger entry across turns.
    def historical_chat_entry(account, key)
      calls = ToolCall::Function.joins(message: :chat).where(chats: { user_id: user.id }, function_name: name)
        .where("tool_calls.function_arguments::text ILIKE ?", "%#{key}%")
      calls.find_each do |call|
        next unless Assistant::TransactionConfirmation.request_key(call) == key

        result = call.function_result
        next unless result.is_a?(Hash)

        entry = if result["success"] && (entry_id = result.dig("transaction", "entry_id"))
          account.entries.find_by(id: entry_id)
        elsif (proposal = result["transaction_proposal"])
          account.entries.find_by(idempotency_key: call.id) || historical_confirmation_entry(account, call, proposal)
        end
        return entry if entry
      end
      nil
    end

    # Older workers keyed the ledger on the user's confirmation even when the
    # provider changed or omitted the proposal UUID on its final tool call.
    def historical_confirmation_entry(account, call, proposal)
      return if call == @approved_call # Already checked via legacy_confirmation_entry.
      review = call.message
      confirmation = review.chat.conversation_messages.where("created_at > ?", review.created_at).ordered.first
      approved = Assistant::TransactionConfirmation.approved_calls(confirmation, user)
      return unless approved.include?(call)

      digest = proposal["digest"]
      return if digest.blank?

      scoped = account.entries.find_by(idempotency_key: confirmation_key(account.id, digest, message: confirmation))
      return scoped if scoped

      entry = account.entries.find_by(idempotency_key: confirmation_key(account.id, message: confirmation))
      return unless entry&.transaction?
      stored = entry.transaction.extra["assistant_create_request_digest"]
      return entry if stored == digest
      return if stored.present?

      # A confirmation/account key predating stored digests identifies its
      # purchase only if this account had one distinct approved proposal.
      digests = approved.filter_map do |item|
        next unless item.function_name == name
        arguments = Assistant::TransactionConfirmation.request_arguments(item)
        next unless arguments&.dig("account_id").to_s.downcase == account.id

        item.function_result.dig("transaction_proposal", "digest")
      end
      entry if digests.uniq == [ digest ]
    end

    def existing_result(entry, attributes, params, digest)
      return error("idempotency_conflict", "idempotency_key is already used by a non-transaction entry.") unless entry.transaction?
      return error("idempotency_conflict", "idempotency_key is already used for a different transaction.") unless same_transaction?(entry, attributes, params, digest)

      success_result(entry.transaction, duplicate: true)
    end

    def same_transaction?(entry, attributes, params, digest)
      transaction = entry.transaction
      original = transaction.extra["assistant_create_request_digest"]
      return original == digest if original

      # Older receipts have only the ledger fields available for comparison.

      entry.name == attributes[:name] &&
        entry.date == attributes[:date] &&
        entry.amount == attributes[:amount] &&
        entry.external_id == attributes[:external_id] &&
        entry.source == attributes[:source] &&
        entry.notes.to_s == params["notes"].to_s &&
        transaction.category_id == attributes[:category]&.id &&
        transaction.merchant_id == attributes[:merchant]&.id &&
        transaction.tag_ids.sort == attributes[:tag_ids].sort
    end

    # Earlier versions shared one key between all proposals on an account.
    # Only a recorded digest proves a legacy receipt belongs to another item.
    def legacy_confirmation_entry(account, digest)
      proposal_entry = account.entries.find_by(idempotency_key: @approved_call.id)
      return proposal_entry if proposal_entry

      scoped = account.entries.find_by(idempotency_key: confirmation_key(account.id, digest))
      return scoped if scoped

      entry = account.entries.find_by(idempotency_key: confirmation_key(account.id))
      original = entry.transaction.extra["assistant_create_request_digest"] if entry&.transaction?
      entry unless original.present? && original != digest
    end

    def confirmation_key(account_id, proposal_digest = nil, message: source_message)
      key = [ message.id, "create_transaction", account_id, proposal_digest ].compact.join(":")
      digest = Digest::SHA256.hexdigest(key).first(32)
      digest[12] = "5"
      digest[16] = ((digest[16].to_i(16) & 0x3) | 0x8).to_s(16)
      [ digest[0, 8], digest[8, 4], digest[12, 4], digest[16, 4], digest[20, 12] ].join("-")
    end

    def success_result(transaction, duplicate:)
      entry = transaction.entry
      {
        success: true,
        created: !duplicate,
        duplicate: duplicate,
        transaction: {
          id: transaction.id,
          entry_id: entry.id,
          account: { id: entry.account.id, name: entry.account.name },
          name: entry.name,
          date: entry.date.iso8601,
          amount: entry.amount.abs.to_s,
          amount_formatted: Money.new(entry.amount.abs, entry.currency).format,
          currency: entry.currency,
          nature: entry.amount.negative? ? "income" : "expense",
          notes: entry.notes,
          category: transaction.category && { id: transaction.category.id, name: transaction.category.name },
          merchant: transaction.merchant && { id: transaction.merchant.id, name: transaction.merchant.name },
          tags: transaction.tags.map { |tag| { id: tag.id, name: tag.name } }
        },
        message: duplicate ? "This transaction was already recorded; no duplicate was created." : "Transaction '#{entry.name}' recorded."
      }
    end

    def error_response?(value)
      value.is_a?(Hash) && value[:success] == false
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
