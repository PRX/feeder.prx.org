require "active_support/concern"

module EpisodeYoutube
  extend ActiveSupport::Concern

  included do
    has_many :youtube_videos, class_name: "Youtube::Video", inverse_of: :episode
    has_one :youtube_config, class_name: "Youtube::EpisodeConfig", autosave: true, validate: true, inverse_of: :episode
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

  # The episode's video on a channel, not counting any it replaced
  def youtube_video(channel_id)
    youtube_videos.current.find_by(channel_id: channel_id)
  end
end
