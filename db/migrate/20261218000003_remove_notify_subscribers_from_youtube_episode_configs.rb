# frozen_string_literal: true

# Notifying a channel's subscribers is the feed's setting alone
class RemoveNotifySubscribersFromYoutubeEpisodeConfigs < ActiveRecord::Migration[8.1]
  def change
    remove_column :youtube_episode_configs, :notify_subscribers, :boolean
  end
end
