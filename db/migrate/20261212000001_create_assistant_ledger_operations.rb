class CreateAssistantLedgerOperations < ActiveRecord::Migration[8.1]
  def change
    create_table :assistant_ledger_operations, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :account, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      # The receipt must outlive deletion of the reviewed transaction.
      t.uuid :parent_transaction_id, null: false
      t.string :tool, null: false
      t.string :token_digest, null: false
      t.string :request_digest, null: false
      t.string :snapshot_digest, null: false
      t.datetime :completed_at
      t.timestamps

      t.index :token_digest, unique: true
      t.index :created_at
    end
  end
end
