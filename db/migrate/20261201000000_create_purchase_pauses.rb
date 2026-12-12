class CreatePurchasePauses < ActiveRecord::Migration[8.1]
  def change
    create_table :purchase_pauses, id: :uuid do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }, index: false
      t.references :entry, type: :uuid, foreign_key: { on_delete: :nullify }
      t.string :name, null: false, limit: 200
      t.text :reason
      t.decimal :estimated_amount, precision: 19, scale: 4, null: false
      t.string :currency, null: false
      t.date :review_on, null: false
      t.string :status, null: false, default: "cooling"
      t.date :declined_on
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[user_id status review_on]
      t.index %i[user_id declined_on], where: "declined_on IS NOT NULL"
      t.index "user_id, lower(name)", unique: true, where: "status IN ('cooling', 'planned')", name: "index_purchase_pauses_on_open_name"
      t.check_constraint "estimated_amount > 0", name: "purchase_pauses_positive_amount"
      t.check_constraint "status IN ('cooling', 'planned', 'declined', 'purchased')", name: "purchase_pauses_valid_status"
      t.check_constraint "(status = 'declined') = (declined_on IS NOT NULL)", name: "purchase_pauses_declined_date"
      t.check_constraint "entry_id IS NULL OR status = 'purchased'", name: "purchase_pauses_purchased_entry"
    end
  end
end
