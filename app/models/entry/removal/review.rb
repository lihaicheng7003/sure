# Only a digest goes into the signed form field or approval record. In
# particular neither notes nor attachment names belong in an assistant reply.
class Entry::Removal::Review
  attr_reader :fees

  def self.for_form(transfer, user:)
    return unless transfer
    return new(user:, fees: [], parts: [], pairs: [ transfer ]) if transfer.fee_transactions.empty?

    fees = Entry.where(entryable_type: "Transaction", entryable_id: transfer.fee_transactions.select(:id))
      .preload(:entryable, :account).to_a
    parts = Entry.where(parent_entry_id: fees.map(&:id)).preload(:entryable).to_a
    allowed = user.family.accounts.writable_by(user).where(id: (fees + parts).map(&:account_id)).ids
    return unless (fees + parts).all? { |e| allowed.include?(e.account_id) }

    nested = Transfer.involving((fees + parts).map(&:entryable_id)).to_a
    new(user:, fees:, parts:, pairs: ([ transfer ] | nested).sort_by(&:id))
  end

  def initialize(user:, fees:, parts:, pairs:, roots: [], lock: false)
    @user, @fees, @parts, @pairs, @roots = user, fees, parts, pairs, roots
    @entries = (roots | fees | parts).sort_by(&:id)
    ids = @entries.map(&:entryable_id)
    @attachments = ActiveStorage::Attachment.where(record_type: "Transaction", record_id: ids, name: "attachments")
      .order(:id).lock(lock).pluck(:record_id, :id, :blob_id)
    @tags = Tagging.where(taggable_type: "Transaction", taggable_id: ids)
      .order(:id).lock(lock).pluck(:taggable_id, :id, :tag_id)
  end

  def digest(tool, reject: nil)
    if @roots.empty?
      legs = Entry.where(entryable_type: "Transaction", entryable_id: @pairs.flat_map(&:leg_ids))
        .order(:id).pluck(:entryable_id, :account_id, :amount, :currency, :date, :name)
    end
    hash_fields([ "ledger-v3", @user.id, tool, reject, @roots.map(&:id), legs, versions(@entries, @pairs) ])
  end

  def token(action, target)
    verifier.generate(web_digest(action, target), expires_in: 30.minutes)
  end

  def verify!(token, action, target)
    raise Entry::Removal::Stale unless token.is_a?(String) && verifier.verified(token) == web_digest(action, target)
  end

  def fee_summary
    fees.map { |fee| "#{fee.account.name} · #{fee.amount.to_s('F')} #{fee.currency}" }.join(", ")
  end

  def details
    details = {}
    if fees.any?
      details[:removed_fees] = fees.sort_by(&:id).map do |fee|
        [ fee, *@parts.select { |child| child.parent_entry_id == fee.id } ].map do |entry|
          prefix = entry.split_child? ? "  ↳ " : ""
          "#{prefix}#{entry.date.iso8601} · #{JSON.generate(entry.account.name)} · #{JSON.generate(entry.name)} · #{entry.amount.to_s('F')} #{entry.currency}"
        end.join("\n")
      end.join("\n")
    end
    count = @entries.count { |e| e.notes.present? } + @pairs.count { |p| p.notes.present? }
    details[:removed_notes] = count if count.positive?
    details[:removed_attachments] = @attachments.size if @attachments.any?
    details
  end

  private
    def verifier
      Rails.application.message_verifier(:ledger_removal)
    end

    def web_digest(action, target)
      fee_ids = fees.map(&:id)
      records = fees + @parts.select { |e| fee_ids.include?(e.parent_entry_id) }
      hash_fields([ @user.id, action, target.id, versions(records, @pairs) ])
    end

    def versions(records, pairs)
      rows = records.sort_by(&:id).map do |e|
        tx = e.transaction
        [ e.id, e.parent_entry_id, e.account_id, e.name, e.amount, e.currency, e.date, e.excluded?, e.notes,
          e.updated_at.iso8601(6), tx.id, tx.transfer_id, tx.kind, tx.category_id, tx.merchant_id, tx.updated_at.iso8601(6) ]
      end
      ids = records.map(&:entryable_id).to_set
      [ rows, pairs.map { |p| [ p.id, p.leg_ids, p.status, p.notes, p.updated_at.iso8601(6) ] },
        @attachments.select { |id,| ids.include?(id) }, @tags.select { |id,| ids.include?(id) } ]
    end

    def hash_fields(fields)
      Digest::SHA256.hexdigest(JSON.generate(fields))
    end
end
