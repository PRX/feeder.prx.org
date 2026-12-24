require "active_support/concern"

module EpisodeYoutube
  extend ActiveSupport::Concern

  included do
    has_many :youtube_videos, class_name: "Youtube::Video", inverse_of: :episode

    # What a form showed for the plain text description when none was written
    attr_accessor :offered_plain_text_description

    # Left blank, the episode's own description is used, as plain text
    normalizes :plain_text_description, with: ->(text) { text.gsub("\r\n", "\n").strip.presence }

    before_validation :follow_description, if: :plain_text_description_changed?

    # YouTube's limits, as it is where the description is used
    validates :plain_text_description, format: {without: Youtube::Metadata::FORBIDDEN, message: :forbidden_characters}, allow_nil: true
    validate :plain_text_description_must_fit
  end

  # The episode's own description as plain text, which a form starts from.
  # It takes its footer from the feed its video is published from.
  def default_plain_text_description
    feed = youtube_feeds.first || podcast.default_feed
    Youtube::Metadata.new(self, feed).default_description.gsub("\r\n", "\n").strip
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

  private

  # A description saved as it was offered goes on following the episode,
  # even where the same save changes the episode's own
  def follow_description
    offered = offered_plain_text_description.to_s.gsub("\r\n", "\n").strip
    self.plain_text_description = nil if [default_plain_text_description, offered].include?(plain_text_description)
  end

  def plain_text_description_must_fit
    max = Youtube::Metadata::MAX_DESCRIPTION_BYTES
    errors.add(:plain_text_description, :too_long, count: max) if plain_text_description.to_s.bytesize > max
  end
end
