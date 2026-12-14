class AddStreamResourceStatic < ActiveRecord::Migration[8.1]
  def change
    add_column :stream_resources, :static, :boolean, default: false
  end
end
