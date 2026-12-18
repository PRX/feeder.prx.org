# frozen_string_literal: true

# A video takes its episode's title; only the description has a version for YouTube
class RemoveTitleFromYoutubeEpisodeConfigs < ActiveRecord::Migration[8.1]
  def change
    remove_column :youtube_episode_configs, :title, :string
  end
end
