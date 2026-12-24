# frozen_string_literal: true

# What an episode's video is given on YouTube where it differs from the
# episode's own: a plain text description
class CreateYoutubeEpisodeConfigs < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_episode_configs do |t|
      t.references :episode, null: false, foreign_key: true, index: {unique: true}
      t.text :description
      t.timestamps
    end
  end
end
