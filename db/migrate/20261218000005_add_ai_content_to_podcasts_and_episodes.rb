# frozen_string_literal: true

# Whether AI-generated content is used: a podcast's answer, and an episode's
# where it has its own. It takes the place of the declaration made only to
# YouTube, on a feed and its episodes.
class AddAiContentToPodcastsAndEpisodes < ActiveRecord::Migration[8.1]
  def change
    add_column :podcasts, :ai_content, :boolean
    add_column :episodes, :ai_content, :boolean

    remove_column :youtube_configs, :contains_synthetic_media, :boolean, null: false, default: false
    remove_column :youtube_episode_configs, :contains_synthetic_media, :boolean
  end
end
