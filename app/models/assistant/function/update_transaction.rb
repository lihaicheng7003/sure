class Assistant::Function::UpdateTransaction < Assistant::Function
  include Assistant::TransactionConfirmation

  AMOUNT_TYPES = %w[income expense inflow outflow].freeze
  # Parameters a read_write share may not send.
  WRITE_ONLY_PARAMS = %w[name date amount type one_time investment_activity_label].freeze

  class << self
    def name
      "update_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Edit a transaction from get_transactions. Send only changed fields.
        In chat use confirmed: false to show the proposal. Sure applies it on
        user approval. External clients must show the proposed changes and
        obtain explicit confirmation before sending confirmed: true.

        A date or amount edit survives sync. get_transactions returns positive
        magnitudes, so pass type for direction. Changing direction requires
        type. A split child cannot be edited. To change a split or transfer's
        date or amount, first unsplit_transaction or unmatch_transfer, then
        restore the split or match after editing.

        one_time marks unusual income or spending. It keeps the transaction
        in history and the largest expenses list but excludes it from budgets,
        income and spending totals. Internal transfers and payments cannot
        be one-time.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[id confirmed],
      properties: {
        id: {
          type: "string",
          description: "Transaction ID from get_transactions"
        },
        confirmed: {
          type: "boolean",
          description: "True only after explicit user confirmation of these changes."
        },
        name: {
          type: "string",
          description: "New transaction name."
        },
        date: {
          type: "string",
          description: "New date, YYYY-MM-DD."
        },
        amount: {
          type: "number",
          description: "Transaction currency. Negative income, positive expense. With type, use magnitude."
        },
        type: {
          type: "string",
          enum: AMOUNT_TYPES,
          description: "Sets direction. Without amount, keeps the existing magnitude."
        },
        notes: {
          type: [ "string", "null" ],
          description: "New notes or null to clear."
        },
        category_id: {
          type: [ "string", "null" ],
          description: "ID from get_categories or null to clear."
        },
        merchant_id: {
          type: [ "string", "null" ],
          description: "ID from get_merchants or null to clear."
        },
        tag_ids: {
          type: "array",
          items: { type: "string" },
          description: "Replace all tags with IDs from get_tags. [] clears them."
        },
        one_time: {
          type: "boolean",
          description: "True for a one-time item, false for a regular item."
        },
        investment_activity_label: {
          type: [ "string", "null" ],
          enum: Transaction::ACTIVITY_LABELS + [ nil ],
          description: "Investment or crypto activity type, or null to clear."
        }
      }
    )
  end

  def call(params = {})
    transaction = find_transaction(params["id"])
    return error("not_found", "Transaction with id '#{params["id"]}' not found.") unless transaction

    # A type-only edit uses the current magnitude. Build the proposal and
    # check the approval against the same locked values we will actually save.
    entry = rule_input = nil
    refusal = transaction.with_lock(requires_new: true) do
      entry = transaction.entry or raise ActiveRecord::RecordNotFound
      entry.lock!
      raise ActiveRecord::RecordNotFound unless entry.transaction? && entry.entryable_id == transaction.id

      entry.entryable = transaction
      rule_input = entry.rule_input_snapshot
      update_locked(transaction, entry, params)
    end
    return refusal if refusal

    entry.apply_immediate_rules_later(changed_from: rule_input)

    {
      success: true,
      transaction: serialize(transaction.reload),
      message: "Transaction '#{transaction.entry.name}' updated."
    }
  rescue ActiveRecord::RecordNotFound
    error("not_found", "Transaction not found.")
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.join("; "))
  end

  private
    def update_locked(transaction, entry, params)
      return error("split_child", "Split child transactions cannot be edited directly. Use the split editor.") if entry.split_child?
      return error("not_authorized", "You do not have permission to update this transaction.") unless permitted_to_update?(entry, params)

      entry_attrs = entry_attributes(params, entry)
      return entry_attrs if error_response?(entry_attrs)

      financial_attrs = financial_attributes(params, entry)
      return financial_attrs if error_response?(financial_attrs)

      entry_attrs.merge!(financial_attrs)
      if financial_change?(financial_attrs, entry)
        refusal = financial_change_refusal(transaction)
        return refusal if refusal
      end

      if params.key?("one_time")
        kind = one_time_kind(params["one_time"], transaction)
        return kind if error_response?(kind)

        # Same nested path as the web toggle, so the kind is locked with the
        # other saved attributes and immediate rules see the change.
        entry_attrs[:entryable_attributes] ||= { id: entry.entryable_id }
        entry_attrs[:entryable_attributes][:kind] = kind
      end

      tag_ids = nil
      if params.key?("tag_ids")
        return error("invalid_tags", "tag_ids must be an array of tag IDs.") unless params["tag_ids"].is_a?(Array)

        tag_ids = params["tag_ids"].map { |id| id.to_s.downcase }.compact_blank.uniq.sort
        return error("invalid_tags", "One or more tag_ids do not belong to the user's family.") unless valid_tag_ids?(tag_ids)
      end

      return error("no_changes", "Provide at least one field to update.") if no_changes?(entry_attrs, params)

      confirmation = confirm_update(params, transaction, entry_attrs, tag_ids)
      return confirmation if confirmation

      entry.update!(entry_attrs)
      kind_changed = entry.entryable.saved_change_to_kind?
      label_changed = entry.entryable.saved_change_to_investment_activity_label?
      # Before the tag saves below, which replace the transaction's
      # saved_changes and would leave the kind and category unlocked.
      entry.lock_saved_attributes!

      if params.key?("tag_ids")
        transaction.tag_ids = tag_ids
        transaction.save!
        transaction.lock_attr!(:tag_ids)
      end

      # Provider imports reclassify the kind (a transfer flag becomes
      # funds_movement) and refill a blank activity label whatever their locks,
      # unless the entry is user-modified, as the web form marks it.
      entry.mark_user_modified! if kind_changed || label_changed

      entry.sync_account_later
      nil
    end

    def confirm_update(params, transaction, entry_attrs, tag_ids)
      target = target_details(transaction)
      changes = {}
      changes[:new_date] = entry_attrs[:date].iso8601 if entry_attrs.key?(:date)
      changes[:new_name] = entry_attrs[:name] if params.key?("name")
      changes[:new_notes] = entry_attrs[:notes] if params.key?("notes")
      if params.key?("category_id")
        changes[:new_category] = family.categories.find_by(id: params["category_id"])&.name
      end
      if params.key?("merchant_id")
        changes[:new_merchant] = available_merchants.find_by(id: params["merchant_id"])&.name
      end
      changes[:new_tags] = family.tags.where(id: tag_ids).order(:name).pluck(:name) if tag_ids
      digest = transaction_digest([ target, entry_attrs, tag_ids, changes ])
      transaction_confirmation(params, digest) do
        if entry_attrs.key?(:amount)
          changes[:new_amount] = entry_attrs[:amount].abs.to_s("F")
          changes[:new_nature] = entry_attrs[:amount].negative? ? "income" : "expense"
        end
        if params.key?("one_time")
          changes[:new_one_time] = I18n.t(params["one_time"] ? "chat.transaction_confirmation.enabled" : "chat.transaction_confirmation.disabled")
        end
        changes[:new_activity_label] = params["investment_activity_label"] if params.key?("investment_activity_label")
        target.merge(changes)
      end
    end

    def find_transaction(id)
      return nil unless valid_uuid?(id)

      family.transactions
        .joins(:entry)
        .where(entries: { account_id: user.accessible_accounts.visible.select(:id) })
        .find_by(id: id)
    end

    def permitted_to_update?(entry, params)
      account = family.accounts.visible.lock("FOR SHARE").find_by(id: entry.account_id)
      return false unless account

      # A share may have been revoked while waiting for the transaction lock.
      account.account_shares.where(user: user).lock("FOR SHARE").load unless account.owned_by?(user)
      policy = AccountPolicy.new(user, account)
      (params.keys & WRITE_ONLY_PARAMS).empty? ? policy.annotate? : policy.update?
    end

    # Changing the date or amount of a split parent would leave its parts on
    # another day or no longer adding up to it, and of a transfer leg would
    # leave its other leg behind (Transfer's amount and date checks only run
    # when the transfer itself is saved). Decided by the Transfer record, not
    # the kind: unmatching a pending auto-match keeps a transfer kind, and the
    # transaction must still be editable then.
    def financial_change_refusal(transaction)
      if transaction.entry.split_parent?
        return error(
          "split_parent",
          "The date and amount of a split transaction come from its parts. Remove the split with unsplit_transaction, change the transaction, then split it again."
        )
      end

      if transaction.transfer.present?
        error(
          "transfer_leg",
          "This transaction is one side of a transfer, whose two sides must keep matching amounts and dates. Remove the transfer with unmatch_transfer, change each transaction, then match them again with match_transfer."
        )
      end
    end

    # A date or amount sent back unchanged is no change, as in API v1's
    # transfer guard, so it doesn't make an annotation of a split or transfer fail.
    def financial_change?(financial_attrs, entry)
      financial_attrs.any? { |attr, value| entry.public_send(attr) != value }
    end

    def financial_attributes(params, entry)
      attrs = {}

      if params.key?("date")
        date = parse_date(params["date"])
        return error("invalid_date", "date must be an ISO 8601 date (YYYY-MM-DD).") unless date

        attrs[:date] = date
      end

      if params.key?("type") && !params["type"].to_s.downcase.in?(AMOUNT_TYPES)
        return error("invalid_type", "type must be one of: #{AMOUNT_TYPES.join(", ")}.")
      end

      if params.key?("amount")
        amount = parse_decimal(params["amount"])
        return error("invalid_amount", "amount must be finite and fit the ledger precision.") if amount.nil?

        signed = signed_amount(amount, params["type"])
        if !params.key?("type") && signed.negative? != entry.amount.negative?
          return error(
            "type_required",
            "amount #{amount.to_s("F")} would turn this #{entry.classification} into #{entry.classification == "income" ? "an expense" : "income"}. get_transactions returns positive amounts: pass type \"#{entry.classification}\" to keep the direction, or the other type to change it."
          )
        end

        attrs[:amount] = signed
      elsif params.key?("type")
        attrs[:amount] = signed_amount(entry.amount, params["type"])
      end

      attrs
    end

    # The sign convention of create_transaction: income/inflow is negative
    # (money in), expense/outflow positive (money out).
    def signed_amount(amount, type)
      case type.to_s.downcase
      when "income", "inflow" then -amount.abs
      when "expense", "outflow" then amount.abs
      else amount
      end
    end

    def parse_date(value)
      return unless /\A\d{4}-\d{2}-\d{2}\z/.match?(value.to_s)

      Date.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    # BigDecimal accepts "Infinity" and "NaN", which must never reach the ledger.
    def parse_decimal(value)
      return nil if value.nil? || value.to_s.strip.empty?

      number = BigDecimal(value.to_s)
      type = Entry.type_for_attribute("amount")
      return unless number.finite? && number.abs < 10**(type.precision - type.scale)

      number if type.cast(number) == number
    rescue ArgumentError, TypeError
      nil
    end

    # Only standard <-> one_time, like the toggle on the transaction page.
    # Transfer kinds belong to a Transfer record and are changed through the
    # transfer tools, so they are rejected rather than reset to standard.
    def one_time_kind(value, transaction)
      unless value == true || value == false
        return error("invalid_one_time", "one_time must be true or false.")
      end

      if transaction.entry.split_parent?
        return error(
          "split_parent",
          "Split transactions cannot be marked one-time: their totals come from the split parts, which take the kind the transaction has when it is split. Remove the split, mark it one-time, then split it again."
        )
      end

      unless transaction.standard? || transaction.one_time?
        return error(
          "not_one_time_eligible",
          "Only regular transactions can be marked one-time. This one is a transfer or payment between accounts (kind: #{transaction.kind.inspect}); unmatch the transfer first."
        )
      end

      value ? "one_time" : "standard"
    end

    def entry_attributes(params, entry)
      entryable_attrs = { id: entry.entryable_id }

      if params.key?("category_id")
        category_id = optional_uuid(params["category_id"])
        return category_id if error_response?(category_id)
        return error("invalid_category", "category_id does not belong to the user's family.") if category_id && !family.categories.exists?(id: category_id)

        entryable_attrs[:category_id] = category_id
      end

      if params.key?("merchant_id")
        merchant_id = optional_uuid(params["merchant_id"])
        return merchant_id if error_response?(merchant_id)
        return error("invalid_merchant", "merchant_id is not available to the user's family.") if merchant_id && !available_merchants.exists?(id: merchant_id)

        entryable_attrs[:merchant_id] = merchant_id
      end

      if params.key?("investment_activity_label")
        label = params["investment_activity_label"]
        unless label.nil? || Transaction::ACTIVITY_LABELS.include?(label)
          return error("invalid_activity_label", "investment_activity_label must be null or one of: #{Transaction::ACTIVITY_LABELS.join(", ")}.")
        end

        entryable_attrs[:investment_activity_label] = label
      end

      attrs = {}
      attrs[:name] = params["name"].to_s.strip if params.key?("name")
      attrs[:notes] = params["notes"] if params.key?("notes")
      attrs[:entryable_attributes] = entryable_attrs if entryable_attrs.keys.size > 1
      attrs
    end

    def optional_uuid(value)
      return nil if value.nil? || value == ""
      return value.to_s.downcase if valid_uuid?(value)

      error("invalid_uuid", "Expected a valid UUID.")
    end

    def valid_tag_ids?(tag_ids)
      family.tags.where(id: tag_ids).count == tag_ids.uniq.size
    end

    def available_merchants
      family.available_merchants_for(user)
    end

    def no_changes?(entry_attrs, params)
      entry_attrs.empty? && !params.key?("tag_ids")
    end

    def serialize(transaction)
      entry = transaction.entry
      {
        id: transaction.id,
        name: entry.name,
        date: entry.date,
        # As get_transactions returns them: a positive amount and its direction.
        amount: entry.amount.abs,
        currency: entry.currency,
        classification: entry.classification,
        notes: entry.notes,
        kind: transaction.kind,
        investment_activity_label: transaction.investment_activity_label,
        category: transaction.category && {
          id: transaction.category.id,
          name: transaction.category.name
        },
        merchant: transaction.merchant && {
          id: transaction.merchant.id,
          name: transaction.merchant.name
        },
        tags: transaction.tags.map { |tag| { id: tag.id, name: tag.name } }
      }
    end

    def error_response?(value)
      value.is_a?(Hash) && value[:success] == false
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
