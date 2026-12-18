# frozen_string_literal: true

# What an episode's video is given on YouTube, where it differs from the
# episode and from its feed's defaults. It replaces fit_metadata, which
# changed what the user wrote for them.
class CreateYoutubeEpisodeConfigs < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_episode_configs do |t|
      t.references :episode, null: false, foreign_key: true, index: {unique: true}
      t.string :title
      t.text :description
      t.boolean :made_for_kids
      t.boolean :contains_synthetic_media
      t.boolean :paid_product_placement
      t.boolean :notify_subscribers
      t.timestamps
    end

    remove_column :youtube_configs, :fit_metadata, :boolean, null: false, default: false
  end
end
