# frozen_string_literal: true

# An episode's own choice of visibility, category and playlists for its
# video, and the playlist each video was added to
class AddYoutubeOptionsToEpisodes < ActiveRecord::Migration[8.1]
  def change
    add_column :youtube_episode_configs, :privacy_status, :string
    add_column :youtube_episode_configs, :category_id, :string
    add_column :youtube_episode_configs, :playlist_ids, :jsonb, null: false, default: {}

    add_column :youtube_videos, :playlist_id, :string
  end
end
