class CreateYoutubeCredentials < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_credentials do |t|
      t.bigint :account_id, null: false
      t.string :channel_id, null: false
      t.string :channel_title
      t.string :long_uploads_status
      t.text :refresh_token
      t.text :access_token
      t.datetime :access_token_expires_at
      t.string :scopes
      t.integer :status, null: false, default: 0
      t.bigint :connected_by_user_id
      t.timestamps
    end

    add_index :youtube_credentials, [:account_id, :channel_id], unique: true
  end
end
