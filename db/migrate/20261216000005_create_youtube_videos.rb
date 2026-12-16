class CreateYoutubeVideos < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_videos do |t|
      t.references :episode, null: false, foreign_key: true
      t.references :feed, foreign_key: {on_delete: :nullify}
      t.references :credential, foreign_key: {to_table: :youtube_credentials, on_delete: :nullify}
      t.string :channel_id, null: false
      t.string :video_id
      t.string :status, null: false, default: "pending"
      t.datetime :superseded_at

      t.bigint :source_media_resource_id
      t.string :source_guid
      t.bigint :source_size
      t.string :source_kind, null: false, default: "original"
      t.jsonb :source_segmentation

      t.text :upload_session_uri
      t.bigint :bytes_uploaded, null: false, default: 0
      t.string :lock_token
      t.datetime :locked_until

      t.string :privacy_status
      t.string :upload_status
      t.string :failure_reason
      t.string :rejection_reason
      t.string :playlist_item_id
      t.jsonb :api_response
      t.string :metadata_digest

      t.datetime :last_checked_at
      t.text :last_error
      t.integer :error_count, null: false, default: 0
      t.datetime :retry_after
      t.datetime :uploaded_at
      t.datetime :published_at
      t.datetime :archived_at
      t.timestamps

      t.index [:episode_id, :channel_id], unique: true, where: "superseded_at IS NULL", name: "index_youtube_videos_on_current_episode_channel"
      t.index :video_id
      t.index [:status, :retry_after]
    end

    add_column :youtube_configs, :fit_metadata, :boolean, null: false, default: false
  end
end
