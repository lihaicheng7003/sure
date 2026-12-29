# frozen_string_literal: true

# Shared lookup, permission and serialization for the split tools
# (split_transaction, unsplit_transaction). They make the same model calls as
# the web split editor and Api::V1::SplitsController: Entry#split_once!,
# Entry#resplit! and Entry#unsplit_once!, which lock the parent so two callers
# can't both insert children.
module Assistant::Function::SplitSupport
  include Assistant::Function::LedgerReview

  CONFIRMED = {
    type: "boolean",
    description: "Use false to preview. External clients must obtain approval and include the returned operation_token when sending true."
  }.freeze

  private
    # Accessible, visible transactions only, same as update_transaction.
    def find_split_transaction(id)
      return nil unless valid_uuid?(id)

      family.transactions
        .joins(:entry)
        .includes(:entry)
        .where(entries: { account_id: user.accessible_accounts.visible.select(:id) })
        .find_by(id: id)
    end

    # A caller holding any id from the split (a child's, say, from
    # get_transactions) operates on the whole split, as in the web editor.
    def review_entry(params)
      found = find_split_transaction(params["id"])
      return unavailable unless found

      entry = found.entry
      entry = entry.parent_entry if entry.split_child?
      return unavailable unless entry
      return error("not_authorized", "You do not have permission to split this transaction.") unless writable_accounts.exists?(id: entry.account_id)

      entry
    end

    # Not memoized: the assistant reuses a function instance across tool
    # rounds, and a category created in an earlier round must be accepted.
    def split_references
      Entry::SplitReferences.for_user(family, user)
    end

    def same_split?(previous, splits, parent_merchant_id)
      return false unless previous.size == splits.size

      stored = previous.map do |part|
        {
          name: part[:name], notes: part[:notes], excluded: part[:excluded],
          amount: part[:classification] == "income" ? -part[:amount].to_d : part[:amount].to_d,
          category_id: part.dig(:category, :id), merchant_id: part.dig(:merchant, :id),
          tag_ids: part[:tags].pluck(:id).sort
        }
      end
      requested = splits.map do |part|
        part.merge(merchant_id: part[:merchant_id] || parent_merchant_id, tag_ids: part[:tag_ids].sort)
      end
      # Identical amounts can occur more than once, in any order.
      stored.tally == requested.tally
    end

    def split_details(splits, transaction)
      categories = family.categories.where(id: splits.pluck(:category_id)).pluck(:id, :name).to_h
      merchants = family.available_merchants_for(user).where(id: splits.pluck(:merchant_id) + [ transaction.merchant_id ]).pluck(:id, :name).to_h
      tags = family.tags.where(id: splits.pluck(:tag_ids).flatten).pluck(:id, :name).to_h
      splits.map do |part|
        {
          name: part[:name], notes: part[:notes], amount: part[:amount].abs.to_s("F"), excluded: part[:excluded],
          category: categories[part[:category_id]], merchant: merchants[part[:merchant_id] || transaction.merchant_id],
          tags: tags.values_at(*part[:tag_ids])
        }.compact
      end
    end

    def split_review_lines(parts, show_notes: false)
      parts.map.with_index(1) do |part, index|
        fields = [ "#{index}. #{JSON.generate(part[:name])}", part[:amount] ]
        if part[:classification]
          fields << I18n.t("transactions.categorizes.show.type_#{part[:classification]}")
        end
        if show_notes && part[:notes].present?
          fields << "#{I18n.t("chat.transaction_confirmation.fields.notes")} #{JSON.generate(part[:notes])}"
        end
        %i[category merchant tags].each do |key|
          next if part[key].blank?

          # Saved parts include IDs. Show only the names and keep untrusted text on one line.
          names = Array.wrap(part[key]).map { |item| JSON.generate(item.is_a?(Hash) ? item[:name] : item) }
          fields << "#{I18n.t("chat.transaction_confirmation.fields.#{key}")} #{names.join(", ")}"
        end
        fields << I18n.t("transactions.calendar.excluded_from_reports") if part[:excluded]
        fields.join(" · ")
      end.join("\n")
    end

    def split_children(entry)
      Transaction.joins(:entry)
        .where(entries: { parent_entry_id: entry.id })
        .preload(:entry, :category, :merchant, :tags)
        .order("entries.created_at, entries.id").to_a
    end

    # Amounts are positive with the direction in classification, as
    # get_transactions returns them, so a response can be sent back as parts.
    def serialize_split(entry)
      children = split_children(entry)
      {
        id: entry.entryable_id,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.abs.to_s("F"),
        classification: split_classification(entry),
        currency: entry.currency,
        split: entry.split_parent?,
        excluded: entry.excluded,
        children: children.map { |child| serialize_split_child(child) }
      }
    end

    def serialize_split_child(transaction)
      entry = transaction.entry
      {
        id: transaction.id,
        name: entry.name,
        notes: entry.notes,
        amount: entry.amount.abs.to_s("F"),
        classification: split_classification(entry),
        excluded: entry.excluded,
        category: transaction.category && { id: transaction.category.id, name: transaction.category.name },
        merchant: transaction.merchant && { id: transaction.merchant.id, name: transaction.merchant.name },
        tags: transaction.tags.sort_by(&:id).map { |tag| { id: tag.id, name: tag.name } }
      }
    end

    def split_classification(entry)
      entry.amount.negative? ? "income" : "expense"
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
