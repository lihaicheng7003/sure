class PreservePurchasePauseSubmissionsAndEstimates < ActiveRecord::Migration[8.1]
  def up
    change_column :purchase_pauses, :estimated_amount, :decimal, precision: 23, scale: 8, null: false

    create_table :purchase_pause_submissions, primary_key: %i[user_id form_key] do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.uuid :form_key, null: false
      t.references :purchase_pause, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
    end
  end

  def down
    if select_value("SELECT EXISTS (SELECT 1 FROM purchase_pauses WHERE estimated_amount <> round(estimated_amount, 4))")
      raise ActiveRecord::IrreversibleMigration, "Existing estimates need more than four decimal places"
    end

    drop_table :purchase_pause_submissions
    change_column :purchase_pauses, :estimated_amount, :decimal, precision: 19, scale: 4, null: false
  end
end
