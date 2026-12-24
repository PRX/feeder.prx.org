require "active_support/concern"

module EpisodeYoutube
  extend ActiveSupport::Concern

  included do
    has_many :youtube_videos, class_name: "Youtube::Video", inverse_of: :episode
    has_one :youtube_config, class_name: "Youtube::EpisodeConfig", autosave: true, validate: true, inverse_of: :episode

    accepts_nested_attributes_for :youtube_config, update_only: true
  end

  # The file published to YouTube: the video as it was uploaded, with no
  # sections removed.
  def youtube_source
    source =
      if video?
        uncut
      elsif medium_passthru?
        media.first
      end

    source if source&.status_complete? && source.video?
  end

  # The episode's feeds that are set up with a YouTube channel
  def youtube_feeds
    feeds.select { |feed| feed.youtube_config.present? && feed.youtube_channel_feed_binding.present? }
  end

  # The episode's video on each of its feeds' channels that has one, or is
  # due one
  def youtube_episodes
    channels = feeds.to_a | youtube_videos.current.filter_map(&:feed)

    channels.select { |feed| feed.youtube_config && feed.youtube_channel_feed_binding }
      .map { |feed| Youtube::Episode.new(feeder_episode: self, feed: feed) }
      .select { |video| video.video || (video.config.publish_enabled? && video_media? && feeds.include?(video.feed)) }
  end

  # The episode's video on a channel, not counting any it replaced
  def youtube_video(channel_id)
    youtube_videos.current.find_by(channel_id: channel_id)
  end
end
