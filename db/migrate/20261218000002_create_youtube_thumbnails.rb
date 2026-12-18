# frozen_string_literal: true

# An image uploaded to be an episode's thumbnail on YouTube, which image an
# episode's videos are to show, and what each video was last given.
class CreateYoutubeThumbnails < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_thumbnails do |t|
      t.references :episode, null: false, foreign_key: true
      t.string :guid, index: {unique: true}
      t.string :original_url
      t.string :url
      t.string :format
      t.integer :width
      t.integer :height
      t.integer :size
      t.integer :status
      t.datetime :replaced_at
      t.datetime :deleted_at
      t.timestamps
    end

    add_column :youtube_episode_configs, :thumbnail_source, :string, null: false, default: "none"
    add_column :youtube_videos, :thumbnail_digest, :string
    add_column :youtube_videos, :thumbnail_error, :text
  end
end
