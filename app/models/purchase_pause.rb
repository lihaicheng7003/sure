class PurchasePause < ApplicationRecord
  include Monetizable

  DEFAULT_WAIT_DAYS = 3
  MAX_ESTIMATE = BigDecimal("999999999999999.99999999")
  ESTIMATE_SCALE = 8

  belongs_to :user
  belongs_to :entry, optional: true
  monetize :estimated_amount

  enum :status, %w[cooling planned declined purchased].index_with(&:itself), validate: true
  attribute :form_key, :uuid
  attribute :review_on, :date, default: -> { Date.current + DEFAULT_WAIT_DAYS }
  normalizes :name, with: ->(name) { name.strip }
  normalizes :currency, with: ->(currency) { currency.strip.upcase }
  around_save ->(_record, save) { PurchasePause.with_private_sql(&save) }

  scope :open_items, -> { where(status: %w[cooling planned]) }
  scope :due, -> { cooling.where(review_on: ..Date.current) }
  scope :declined_this_month, -> { declined.where(declined_on: Date.current.all_month) }
  scope :with_item_name, ->(name) { where("LOWER(name) = LOWER(?)", name.to_s.strip) }
  scope :review_order, -> {
    in_order_of(:status, %w[cooling planned declined purchased]).order(Arel.sql("CASE WHEN status = 'cooling' THEN review_on END"))
  }

  validates :name, presence: true, length: { maximum: 200 }
  validates :reason, length: { maximum: 2000 }
  validates :currency, inclusion: { in: Money::Currency.all.values.pluck("iso_code") }
  validate :validate_estimate, if: -> { new_record? || estimated_amount_came_from_user? || will_save_change_to_currency? }
  validates :review_on, presence: true
  validates :review_on, comparison: { greater_than: -> { Date.current } }, on: :create, allow_nil: true

  def self.review_summary
    rewards = declined_this_month.group(:currency).order(:currency).pluck(:currency, Arel.sql("COUNT(*)"), Arel.sql("SUM(estimated_amount)"))
    { due: due.count, count: rewards.sum { |_, count, _| count }, amounts: rewards.map { |currency, _, sum| Money.new(sum, currency) } }
  end

  # Unprepared statements embed private values in the SQL itself, outside
  # Rails' bind-parameter filter. Keep higher-severity diagnostics available.
  def self.with_private_sql
    return yield unless logger&.debug?

    logger.silence(Logger::INFO) { yield }
  end

  def capture
    unless form_key
      self.form_key = SecureRandom.uuid
      valid?
      errors.add(:base, :refresh_form)
      return self
    end

    # A second form for an open item must keep pointing at that item even
    # after it closes. Store each accepted form and its result atomically.
    user.with_lock("FOR NO KEY UPDATE") do
      receipt = Submission.find_by(user: user, form_key: form_key)
      next receipt.purchase_pause if receipt
      item = self.class.with_private_sql { user.purchase_pauses.open_items.with_item_name(name).first }
      if item
        next self unless valid?
      else
        next self unless save

        item = self
      end
      Submission.create!(user: user, form_key: form_key, purchase_pause: item)
      item
    end
  end

  def ready_to_decide?
    !purchased? && (!cooling? || review_on <= Date.current)
  end

  def earliest_next_review_on
    cooling? ? [ Date.tomorrow, review_on.tomorrow ].max : Date.tomorrow
  end

  def suggested_review_on
    [ Date.current + DEFAULT_WAIT_DAYS, earliest_next_review_on ].max
  end

  def correct_estimate(amount:, currency:, version:)
    with_current_version(version) do
      next reject_review(:estimate_locked) unless cooling?

      update(estimated_amount: amount, currency: currency)
    end
  end

  # Only link to a posted purchase the owner can still see. A split's parent
  # represents the receipt. Reuse this scope when displaying an existing link.
  def eligible_expenses(query: nil)
    entries = Entry.where(account_id: user.accessible_accounts.visible.select(:id), entryable_type: "Transaction",
                          entryable_id: Transaction.where.not(kind: Transaction::TRANSFER_KINDS).select(:id), parent_entry_id: nil)
                   .where("entries.amount > 0").where(date: ..Date.current).not_excluded_or_split_parent.excluding_pending
    return entries if query.blank?

    entries.where("entries.name ILIKE ?", "%#{Entry.sanitize_sql_like(query)}%")
  end

  def review(decision, version:, next_review: nil, expense_id: nil)
    with_current_version(version) do
      case decision
      when "decline", "plan"
        next reject_review(:not_ready) unless ready_to_decide?

        if decision == "decline"
          update(status: :declined, declined_on: declined_on || Date.current)
        else
          update(status: :planned, declined_on: nil)
        end
      when "postpone"
        date = self.class.type_for_attribute("review_on").cast(next_review)
        earliest = earliest_next_review_on
        next reject_review(:future_date, date: I18n.l(earliest)) unless date && date >= earliest

        update(status: :cooling, review_on: date, declined_on: nil, entry_id: nil)
      when "purchase"
        if expense_id.present?
          expense = eligible_expenses.lock("FOR KEY SHARE").find_by(id: expense_id)
          next reject_review(:invalid_expense) unless expense
        end
        update(status: :purchased, declined_on: nil, entry_id: expense&.id || entry_id)
      else
        reject_review(:invalid_decision)
      end
    end
  rescue ActiveRecord::RecordNotUnique
    reload
    reject_review(:already_open)
  end

  private
    def with_current_version(version)
      # Capture and reopening both change which item owns an open name.
      # Take the owner's lock first in both paths.
      user.with_lock("FOR NO KEY UPDATE", requires_new: true) do
        reload(lock: true)
        errors.clear
        next reject_review(:stale) unless version.to_s == lock_version.to_s

        yield
      end
    end

    def reject_review(error, **options)
      errors.add(:base, error, **options)
      false
    end

    def validate_estimate
      amount = BigDecimal(estimated_amount_before_type_cast.to_s, exception: false)
      return errors.add(:estimated_amount, :not_a_number) unless amount&.finite?

      precision = Money::Currency.all.dig(currency.to_s.downcase, "default_precision") || ESTIMATE_SCALE
      if amount <= 0
        errors.add(:estimated_amount, :greater_than, count: 0)
      elsif amount > MAX_ESTIMATE
        errors.add(:estimated_amount, :less_than_or_equal_to, count: MAX_ESTIMATE.to_s("F"))
      elsif amount != amount.round(precision)
        errors.add(:estimated_amount, :precision, count: precision)
      end
    end
end
