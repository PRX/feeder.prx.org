# frozen_string_literal: true

# An image uploaded to be shown wherever an episode's video is, such as its
# thumbnail on YouTube
class CreateEpisodePreviewImages < ActiveRecord::Migration[8.1]
  def change
    create_table :episode_preview_images do |t|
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
  end
end
