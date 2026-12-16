class ChangeMediaResourceFileSizeToBigint < ActiveRecord::Migration[8.1]
  def up
    change_column :media_resources, :file_size, :bigint
  end

  def down
    change_column :media_resources, :file_size, :integer
  end
end
