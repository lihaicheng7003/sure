class AddToolCallRoundsToMessages < ActiveRecord::Migration[8.1]
  def change
    add_column :messages, :tool_call_rounds, :jsonb, default: [], null: false
  end
end
