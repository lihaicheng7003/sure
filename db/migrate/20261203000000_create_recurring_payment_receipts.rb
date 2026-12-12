class CreateRecurringPaymentReceipts < ActiveRecord::Migration[8.1]
  def change
    create_table :recurring_payment_receipts, id: :uuid do |t|
      t.references :recurring_occurrence, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.uuid :idempotency_key
      t.date :due_on, null: false
      t.date :paid_on, null: false
      t.decimal :amount, precision: 19, scale: 4, null: false
      t.boolean :settled, null: false
      t.timestamps

      t.index [ :user_id, :idempotency_key ], unique: true, where: "idempotency_key IS NOT NULL",
        name: "idx_recurring_payment_receipts_user_key"
    end

    create_table :recurring_payment_receipt_messages, id: :uuid do |t|
      t.references :recurring_payment_receipt, type: :uuid, null: false, index: { name: "idx_payment_receipt_messages_receipt" }, foreign_key: { on_delete: :cascade }
      t.references :source_message, type: :uuid, null: false, index: false, foreign_key: { to_table: :messages, on_delete: :cascade }
      t.boolean :default_occurrence, null: false
      t.index [ :source_message_id, :recurring_payment_receipt_id ], unique: true, name: "idx_payment_receipt_messages_once"
    end
  end
end
