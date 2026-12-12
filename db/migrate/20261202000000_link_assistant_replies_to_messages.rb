class LinkAssistantRepliesToMessages < ActiveRecord::Migration[8.1]
  def change
    add_reference :messages, :reply_to, type: :uuid, foreign_key: { to_table: :messages, on_delete: :nullify }
  end
end
