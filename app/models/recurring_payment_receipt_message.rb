class RecurringPaymentReceiptMessage < ApplicationRecord
  belongs_to :recurring_payment_receipt
  belongs_to :source_message, class_name: "UserMessage"
end
