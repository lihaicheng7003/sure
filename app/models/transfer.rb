class Transfer < ApplicationRecord
  belongs_to :inflow_transaction, class_name: "Transaction", inverse_of: :transfer_as_inflow
  belongs_to :outflow_transaction, class_name: "Transaction", inverse_of: :transfer_as_outflow

  has_many :fee_transactions, class_name: "Transaction", dependent: :destroy

  attr_accessor :source_fee_amount, :destination_fee_amount, :tag_ids

  enum :status, { pending: "pending", confirmed: "confirmed", needs_review: "needs_review" }

  scope :involving, ->(ids) { where(inflow_transaction_id: ids).or(where(outflow_transaction_id: ids)) }
  scope :awaiting_review, -> { where(status: %w[pending needs_review]) }
  # Even pending imports can carry user data. A zero-valued fee is still a row.
  scope :protected_matches, -> {
    where.not(status: "pending")
      .or(where.not(notes: [ nil, "" ]))
      .or(where(id: Transaction.where.not(transfer_id: nil).select(:transfer_id)))
  }

  validate :legs_available

  validate :transfer_has_different_accounts
  validate :transfer_amounts_and_dates, unless: :needs_review?
  validate :transfer_has_same_family

  # Runs on every destroy, including the cascade when one leg's transaction
  # (or its entry) is deleted, so the surviving leg never keeps a transfer kind
  # without a transfer.
  before_destroy :release_transactions
  # Destroying locks this row before the fee transactions and the legs, the
  # order confirm! and Entry#unsplit! take them in, so an unlink and a confirm
  # or unsplit do not deadlock each other.
  before_destroy :lock_row, prepend: true
  # A principal-only loan replays a linked payment as principal and an unlinked
  # one as a full instalment, so its balance changes when the link goes.
  after_destroy_commit :sync_principal_only_loan_legs_later

  # Raised by with_edit_lock when the transfer was deleted before its row lock
  # was taken, as when Auto Match displaces a pending guess.
  class Removed < StandardError; end

  class << self
    def lock_legs(ids)
      Transaction.where(id: ids).order(:id).lock.pluck(:id)
    end

    # How long an edit waits for any row lock before giving up.
    def edit_lock_timeout
      "5s"
    end

    # The outflow leg's kind for a transfer into this account. Transfer::Creator,
    # Family::DataImporter, auto-matching, rules and manual matches all call
    # it (the inflow leg is always funds_movement, see kind_for_leg).
    # from_account: an investment/crypto destination only counts as a
    # contribution when the source isn't itself an investment/crypto account,
    # otherwise it's a plain funds movement.
    def kind_for_account(account, from_account: nil)
      if account.loan?
        "loan_payment"
      elsif account.credit_card?
        "cc_payment"
      elsif account.investment? || account.crypto?
        if from_account && (from_account.investment? || from_account.crypto?)
          "funds_movement"
        else
          "investment_contribution"
        end
      elsif account.liability?
        "cc_payment"
      else
        "funds_movement"
      end
    end
  end

  def leg_ids
    [ outflow_transaction_id, inflow_transaction_id ]
  end

  def plain_suggestion?
    pending? && !Transfer.protected_matches.exists?(id: id)
  end

  def has_source_fee?
    derived_source_fee_amount > 0
  end

  def has_destination_fee?
    derived_destination_fee_amount > 0
  end

  def has_fees?
    has_source_fee? || has_destination_fee?
  end

  def total_fee
    derived_source_fee_amount + derived_destination_fee_amount
  end

  def derived_source_fee_amount
    fee_transactions.joins(:entry).where(entries: { account_id: from_account.id }).sum("entries.amount")
  end

  def derived_destination_fee_amount
    fee_transactions.joins(:entry).where(entries: { account_id: to_account.id }).sum("entries.amount")
  end

  def amount_abs
    inflow_transaction&.entry&.amount_money&.abs || Money.new(0, from_account&.currency || "USD")
  end

  def name
    acc = to_account
    if payment?
      acc ? "Payment to #{acc.name}" : "Payment"
    else
      acc ? "Transfer to #{acc.name}" : "Transfer"
    end
  end

  def payment?
    to_account&.liability?
  end

  def loan_payment?
    outflow_transaction&.kind == "loan_payment"
  end

  def liability_payment?
    outflow_transaction&.kind == "cc_payment"
  end

  def regular_transfer?
    outflow_transaction&.kind == "funds_movement"
  end

  def transfer_type
    return "loan_payment" if loan_payment?
    return "liability_payment" if liability_payment?
    "transfer"
  end

  # The kind a leg carries while this transfer exists: the outflow by the
  # destination account (unless the user chose whether it is an investment
  # contribution), the inflow always funds_movement.
  def kind_for_leg(transaction)
    return "funds_movement" if transaction.id == inflow_transaction_id
    return transaction.kind if investment_contribution_chosen?(transaction)

    Transfer.kind_for_account(to_account, from_account: from_account)
  end

  # A transfer into an investment or crypto account counts as an investment
  # contribution (a budgeted expense) by default. A user can make it a plain
  # transfer instead, e.g. when a brokerage or crypto account only converts
  # money into another currency.
  def investment_contribution_switchable?
    confirmed? && contribution_by_default?
  end

  def investment_contribution?
    kind_for_leg(outflow_transaction) == "investment_contribution"
  end
  alias_method :investment_contribution, :investment_contribution?

  # The user's explicit choice from update_investment_contribution!, or nil
  # while the transfer follows the default for its destination account.
  def investment_contribution_choice
    investment_contribution? if investment_contribution_chosen?(outflow_transaction)
  end

  # Switches the outflow between investment_contribution and funds_movement
  # and locks the kind, so provider syncs and Transfer::InvestmentKindReconciler
  # keep the choice. The Investment Contributions category follows the switch,
  # since a plain transfer is uncategorized (see
  # Transaction::UNCATEGORIZED_EXCLUDED_KINDS); any other category stays.
  #
  # @return [Boolean] false when this transfer cannot be switched
  def update_investment_contribution!(enabled)
    return false unless investment_contribution_switchable?

    Transfer.transaction do
      # Lock before reading the category, so a concurrent category change is
      # not overwritten by a value derived from a stale read.
      outflow_transaction.lock!

      outflow_attrs = { kind: enabled ? "investment_contribution" : "funds_movement" }
      category = outflow_transaction.category

      if enabled && category.nil?
        outflow_attrs[:category] = to_account.family.investment_contributions_category
      elsif !enabled && category && Category.all_investment_contributions_names.include?(category.name)
        outflow_attrs[:category] = nil
      end

      outflow_transaction.update!(outflow_attrs)
      outflow_transaction.lock_attr!(:kind)
    end

    true
  end

  # Based on the destination account rather than outflow_transaction.kind,
  # which can be stale on rows a provider sync overwrote before
  # Account::ProviderImportAdapter derived matched legs from their transfer
  # (see Transaction#payment?, which has the same to_account-based reasoning).
  def categorizable?
    return false unless to_account

    !Transaction::UNCATEGORIZED_EXCLUDED_KINDS.include?(kind_for_leg(outflow_transaction))
  end

  # Runs the block in a transaction holding this transfer's row lock, taken and
  # reloaded before the block runs. Auto Match locks a pending guess the same
  # way before displacing it, so an edit can't write a fee or leg against a
  # transfer that is being deleted. Every lock wait in the transaction is
  # bounded by edit_lock_timeout, and raises ActiveRecord::LockWaitTimeout
  # past it, so a long Auto Match run can't hold the request. The timeout is
  # SET LOCAL, so it lasts until the outermost transaction ends; call this
  # outside any open transaction.
  def with_edit_lock
    Transfer.transaction do
      Transfer.connection.select_value(
        Transfer.sanitize_sql_array([ "SELECT set_config('lock_timeout', ?, true)", Transfer.edit_lock_timeout ])
      )
      begin
        lock!
      rescue ActiveRecord::RecordNotFound
        raise Removed
      end
      yield
    end
  end

  # Older transfer forms used a bare UUID for the outflow and a derived
  # inflow key. A single leg or a later match of two purchases is not proof
  # that the transfer owns a purchase's retry key.
  def owned_creation_key
    return creation_key if creation_key.present?
    return if pending?

    debit = outflow_transaction&.entry
    credit = inflow_transaction&.entry
    key = debit&.idempotency_key
    return unless UuidFormat.valid?(key) && credit&.idempotency_key == "#{key}-inflow"
    return unless debit.user_modified? && credit.user_modified?
    return if [ outflow_transaction, inflow_transaction ].any? { |leg| leg.extra.is_a?(Hash) && leg.extra.key?("assistant_create_request_digest") }

    key
  end

  def reject!
    Transfer.transaction do
      RejectedTransfer.find_or_create_by!(inflow_transaction_id: inflow_transaction_id, outflow_transaction_id: outflow_transaction_id)
      destroy!
    end
  end

  # Auto-matched transfers start out pending and leave both transactions as
  # they were, so an unconfirmed suggestion never moves budgets or reports.
  # The transfer kinds (and the Investment Contributions category) only apply
  # once the user confirms the match.
  def confirm!
    Transfer.transaction do
      # Raises RecordNotFound when the transfer was removed in the meantime,
      # for example with an unsplit part, instead of giving its surviving leg a
      # transfer kind.
      current = Transfer.lock.find(id)
      reload if current.status != status
      update!(status: "confirmed")

      # The kind is determined by the DESTINATION account (inflow), matching Transfer::Creator logic
      outflow_kind = kind_for_leg(outflow_transaction)
      outflow_attrs = { kind: outflow_kind }

      if outflow_kind == "investment_contribution" && outflow_transaction.category_id.blank?
        category = to_account.family.investment_contributions_category
        outflow_attrs[:category] = category if category.present?
      end

      inflow_transaction.update!(kind: "funds_movement")
      outflow_transaction.update!(outflow_attrs)
    end

    # The legs just stopped being ordinary transactions, so a bill suggestion
    # detected from them can now be retired. A family that never syncs would
    # otherwise keep it until someone reruns detection by hand. Scheduling
    # waits for every enclosing transaction: the debounce timestamp lives in
    # the cache, and a rolled-back confirmation must not supersede a queued run.
    family = to_account.family
    ActiveRecord.after_all_transactions_commit { RecurringTransaction.identify_patterns_for(family) }
  end

  def date
    inflow_transaction&.entry&.date
  end

  def date_window_days
    pending? ? 4 : 30
  end

  def dates_within_window?(first, second)
    (first - second).abs <= date_window_days
  end

  def ready_to_confirm?
    pairing_discrepancies(inflow_transaction.entry, outflow_transaction.entry, days: 30).empty?
  end

  # Called under the transfer lock, after both the entry and its provider
  # metadata have been saved. Keep the link, notes and fee entries for review.
  def review_provider_correction!(entry)
    return if needs_review?
    discrepancies = pairing_discrepancies(*saved_legs, days: date_window_days)
    return if discrepancies.empty?

    was_confirmed = confirmed?
    update!(status: :needs_review)
    if was_confirmed
      [ inflow_transaction, outflow_transaction ].each do |leg|
        leg = entry.transaction if leg.id == entry.entryable_id
        leg.update!(kind: "standard") if leg.transfer? && !leg.locked?(:kind)
      end
    end
    DebugLogEntry.capture(category: "provider_sync", level: "warn", message: "Provider correction requires a transfer review",
      source: self.class.name, provider_key: entry.source, account: entry.account, family: entry.account.family,
      account_provider: entry.account.account_providers.detect { |link| link.provider_type.delete_suffix("Account").underscore == entry.source },
      metadata: { entry_id: entry.id, transfer_id: id, discrepancies: discrepancies })
  end

  def sync_account_later
    inflow_transaction&.entry&.sync_account_later
    outflow_transaction&.entry&.sync_account_later
    fee_transactions.each { |t| t.entry&.sync_account_later }
  end

  def principal_only_loan_transfer?
    [ from_account, to_account ].compact.any? { |account| principal_only_loan?(account) }
  end

  def to_account
    inflow_transaction&.entry&.account
  end

  def from_account
    outflow_transaction&.entry&.account
  end

  private
    def legs_available
      assigning_legs = new_record? || will_save_change_to_inflow_transaction_id? || will_save_change_to_outflow_transaction_id?
      return unless assigning_legs || will_save_change_to_status?(to: "confirmed")
      ids = [ inflow_transaction_id, outflow_transaction_id ].compact
      return if ids.empty?

      # The unique index covers the pair. Serialize competitors for either leg
      # before checking occupancy, including matches that swap a leg's role.
      Transfer.lock_legs(ids)
      occupied = Transfer.uncached do
        parents = Entry.where(entryable_type: "Transaction", entryable_id: ids).select(:id)
        errors.add(:base, :split_parent) if Entry.where(parent_entry_id: parents).exists?

        Transfer.involving(ids).where.not(id: id).pluck(:inflow_transaction_id, :outflow_transaction_id).flatten
      end
      errors.add(:inflow_transaction_id, :taken) if occupied.include?(inflow_transaction_id)
      errors.add(:outflow_transaction_id, :taken) if occupied.include?(outflow_transaction_id)
    end

    # Reads the status under the lock. When a confirm committed after the
    # caller loaded this transfer, the legs it loaded are stale too, so they are
    # read again: release_transactions resets the kinds the confirm set.
    def lock_row
      current_status = Transfer.where(id: id).lock.pick(:status)
      return if current_status.nil? || current_status == status

      self.status = current_status
      inflow_transaction&.reload
      outflow_transaction&.reload
    end

    def contribution_by_default?
      to_account.present? && Transfer.kind_for_account(to_account, from_account: from_account) == "investment_contribution"
    end

    # The outflow kind update_investment_contribution! set and locked.
    def investment_contribution_chosen?(transaction)
      transaction.locked?(:kind) &&
        %w[investment_contribution funds_movement].include?(transaction.kind) &&
        contribution_by_default?
    end

    # Gives each surviving transaction back its standalone state. When the
    # transfer goes because one leg is being deleted (dependent: :destroy on
    # Transaction), that leg is skipped.
    def release_transactions
      deleted_leg_key = destroyed_by_association&.foreign_key&.to_s
      form_key = owned_creation_key

      { "inflow_transaction_id" => inflow_transaction, "outflow_transaction_id" => outflow_transaction }.each do |key, transaction|
        next if transaction.nil? || key == deleted_leg_key
        next unless Transaction.exists?(transaction.id)
        begin
          # A pending auto-match never changed the kind (see #confirm!), so a
          # transfer kind on its transactions predates the match and stays.
          if transaction.transfer? && !pending?
            transaction.update!(kind: "standard")
            # A kind locked by update_investment_contribution! belonged to this transfer.
            transaction.unlock_attr!(:kind) if transaction.locked?(:kind)
          end
          # A standalone form or assistant request must still find its
          # entry after unlinking. Clear only this form's exact role key.
          if form_key
            expected = key == "inflow_transaction_id" ? "#{form_key}-inflow" : form_key
            Entry.where(id: transaction.entry&.id, idempotency_key: expected).update_all(idempotency_key: nil)
          end
        rescue ActiveRecord::RecordNotFound
        rescue NoMethodError
          next
        end
      end
    end

    def principal_only_loan?(account)
      account.loan? && account.loan.amortizable? && account.loan.principal_only_transfers?
    end

    # Only the loan's balance depends on the link. Skips a leg whose entry went
    # with this transfer.
    def sync_principal_only_loan_legs_later
      [ inflow_transaction, outflow_transaction ].each do |transaction|
        entry = transaction&.entry
        next unless entry && Entry.exists?(entry.id) && principal_only_loan?(entry.account)

        begin
          entry.sync_account_later(fresh_balance: true)
        rescue StandardError => e
          # The unlink committed. Do not abort the other after-commit refreshes.
          Rails.logger.error("Failed to queue loan refresh for account #{entry.account_id} (#{e.class})")
        end
      end
    end

    def transfer_has_different_accounts
      return unless inflow_transaction&.entry && outflow_transaction&.entry
      errors.add(:base, :different_accounts) if to_account == from_account
    end

    def transfer_has_same_family
      return unless inflow_transaction&.entry && outflow_transaction&.entry
      errors.add(:base, :same_family) unless to_account&.family == from_account&.family
    end

    def transfer_amounts_and_dates
      pairing_discrepancies(*saved_legs, days: date_window_days).each do |reason|
        errors.add(:base, reason, **(reason == :within_days ? { count: date_window_days } : {}))
      end
    end

    def saved_legs
      # A candidate may have been loaded before a concurrent edit committed.
      ids = [ inflow_transaction_id, outflow_transaction_id ].compact
      stored = Entry.uncached do
        Entry.where(entryable_type: "Transaction", entryable_id: ids).select(:entryable_id, :amount, :currency, :date).index_by(&:entryable_id)
      end
      [ stored[inflow_transaction_id] || inflow_transaction&.entry, stored[outflow_transaction_id] || outflow_transaction&.entry ]
    end

    def pairing_discrepancies(inflow, outflow, days:)
      return [] unless inflow && outflow

      reasons = []
      if !inflow.amount.negative? || !outflow.amount.positive? || (inflow.currency == outflow.currency && inflow.amount != -outflow.amount)
        reasons << :opposite_amounts
      end
      reasons << :within_days if inflow.date && outflow.date && (inflow.date - outflow.date).abs > days
      reasons
    end
end
