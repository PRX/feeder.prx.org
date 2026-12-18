# frozen_string_literal: true

# An episode's preview image is the one uploaded for it, or there is none
class RemoveThumbnailSourceFromYoutubeEpisodeConfigs < ActiveRecord::Migration[8.1]
  def change
    remove_column :youtube_episode_configs, :thumbnail_source, :string, null: false, default: "none"
  end
end
