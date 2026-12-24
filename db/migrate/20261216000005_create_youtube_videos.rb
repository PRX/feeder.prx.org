class CreateYoutubeVideos < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_videos do |t|
      t.references :episode, null: false, foreign_key: true
      t.references :feed, foreign_key: {on_delete: :nullify}
      t.references :credential, foreign_key: {to_table: :youtube_credentials, on_delete: :nullify}
      t.string :channel_id, null: false
      t.string :video_id
      t.datetime :superseded_at

      t.string :source_kind, null: false, default: "original"
      t.jsonb :source_segmentation

      t.text :upload_session_uri
      t.bigint :bytes_uploaded, null: false, default: 0
      t.string :job_id
      t.datetime :heartbeat_at

      t.string :failure_reason
      t.string :playlist_item_id
      t.string :metadata_digest
      t.string :thumbnail_digest
      t.text :thumbnail_error

      t.text :last_error
      t.integer :error_count, null: false, default: 0
      t.datetime :retry_after
      t.datetime :uploaded_at
      t.datetime :published_at
      t.datetime :archived_at
      t.timestamps

      t.index [:episode_id, :channel_id], unique: true, where: "superseded_at IS NULL", name: "index_youtube_videos_on_current_episode_channel"
      t.index :video_id
    end
  end
end
