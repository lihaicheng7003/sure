class RecurringPaymentReceipt < ApplicationRecord
  belongs_to :recurring_occurrence
  belongs_to :user
  has_many :message_links, class_name: "RecurringPaymentReceiptMessage", dependent: :delete_all

  scope :for_turn, ->(series, message) {
    joins(:message_links).where(recurring_payment_receipt_messages: { source_message_id: message.id },
      recurring_occurrence_id: series.recurring_occurrences.select(:id))
  }
  scope :default_for_turn, -> { where(recurring_payment_receipt_messages: { default_occurrence: true }) }

  def remember_for!(message, default_occurrence:)
    return unless message
    message_links.find_or_create_by!(source_message: message) { |link| link.default_occurrence = default_occurrence }
  end

  def matches?(series, due_on:, paid_on:, amount:)
    recurring_occurrence.recurring_transaction_id == series.id &&
      (due_on.nil? || self.due_on == due_on) &&
      (paid_on.nil? || self.paid_on == paid_on) &&
      (amount.nil? ? settled? : self.amount == amount)
  end
end
