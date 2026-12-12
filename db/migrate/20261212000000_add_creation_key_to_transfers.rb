class AddCreationKeyToTransfers < ActiveRecord::Migration[8.1]
  def change
    add_column :transfers, :creation_key, :string
  end
end
