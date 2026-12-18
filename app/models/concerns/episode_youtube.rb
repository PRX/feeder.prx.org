require "active_support/concern"

module EpisodeYoutube
  extend ActiveSupport::Concern

  included do
    has_many :youtube_videos, class_name: "Youtube::Video", inverse_of: :episode
    has_one :youtube_config, class_name: "Youtube::EpisodeConfig", autosave: true, validate: true, inverse_of: :episode
    has_many :youtube_thumbnails, -> { order("created_at DESC") }, class_name: "Youtube::Thumbnail", autosave: true, dependent: :destroy, inverse_of: :episode
    has_one :ready_youtube_thumbnail, -> { complete_or_replaced.order("created_at DESC") }, class_name: "Youtube::Thumbnail"

    accepts_nested_attributes_for :youtube_config, update_only: true
    accepts_nested_attributes_for :youtube_thumbnails, allow_destroy: true, reject_if: ->(t) { t[:id].blank? && t[:original_url].blank? }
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

  # Whether the episode has, or is due, a video file to publish
  def youtube_candidate?
    video? || (medium_passthru? && !!media.first&.video?)
  end

  # The episode's feeds that are set up with a YouTube channel
  def youtube_feeds
    feeds.select { |feed| feed.youtube_config.present? && feed.youtube_channel_feed_binding.present? }
  end

  # The episode's video on a channel, not counting any it replaced
  def youtube_video(channel_id)
    youtube_videos.current.find_by(channel_id: channel_id)
  end
end
