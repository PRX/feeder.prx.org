class AddStreamRecordingUrlType < ActiveRecord::Migration[8.1]
  def change
    add_column :stream_recordings, :url_type, :string
  end
end
