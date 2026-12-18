require "active_support/concern"

module FeedYoutube
  extend ActiveSupport::Concern
  include AdvisoryLocks

  included do
    has_one :youtube_channel_feed_binding,
      class_name: "Youtube::ChannelFeedBinding",
      dependent: :destroy,
      autosave: true,
      validate: true,
      inverse_of: :feed
    has_one :youtube_config,
      class_name: "Youtube::Config",
      dependent: :destroy,
      autosave: true,
      validate: true,
      inverse_of: :feed

    before_validation :apply_youtube_settings
    validate :youtube_settings_must_be_valid
    after_save :clear_youtube_settings
  end

  # The feed form's YouTube settings, saved with the feed.
  def youtube_settings
    @youtube_settings ||= Youtube::FeedSettings.new(self)
  end

  def youtube_settings=(attributes)
    @youtube_settings = Youtube::FeedSettings.new(self, attributes || {})
  end

  # Reloading drops unsaved settings, since they cache the feed's records.
  def reload(*)
    @youtube_settings = nil
    super
  end

  # Megaphone hosts its own episodes, so its feeds have no video to publish.
  def youtube_connectable?
    !is_a?(Feeds::MegaphoneFeed)
  end

  def youtube_enabled?
    Youtube.enabled_for?(podcast_id)
  end

  # Whether the publishing pipeline uploads this feed's videos. A credential
  # that needs reconnecting pauses it.
  def publish_youtube?
    return false unless youtube_enabled? && youtube_config&.publish_enabled?

    !!youtube_channel_feed_binding&.credential&.active?
  end

  # Configured integrations, including those whose publishing is paused.
  def integration_types
    youtube_config.present? ? super + [:youtube] : super
  end

  def integration_config(integration)
    (integration == :youtube) ? youtube_config : super
  end

  def publish_integration?(integration)
    (integration == :youtube) ? publish_youtube? : super
  end

  # The pipeline's part is to find the videos with work left, from feeder's
  # own records. The work is YouTube's to take its time over, so it runs in
  # its own job, and the pipeline comes back to see how it went.
  def publish_integration!(integration, heartbeat: nil)
    return super unless integration == :youtube
    return unless publish_integration?(integration)

    unfinished = Youtube::Publisher.new(self).mark_deliveries!
    return if unfinished.empty?

    Youtube::PublishJob.perform_later(self)
    raise Youtube::DeliveryUnfinishedError.new(unfinished)
  end

  # Whether an episode has, or is due, a video on this feed's channel.
  def integration_episode?(episode, integration)
    return super unless integration == :youtube

    youtube_episode = integration_episode(episode, integration)
    !!youtube_episode && (youtube_episode.video.present? || youtube_episode.candidate?)
  end

  # The YouTube facade for an episode. YouTube state is scoped to a channel,
  # so the facade is built from this feed's connection.
  def integration_episode(episode, integration)
    return super unless integration == :youtube

    Youtube::Episode.new(feeder_episode: episode, feed: self) if youtube_config && youtube_channel_feed_binding
  end

  # One run at a time brings the feed's videos in line. Returns false,
  # without waiting, when another has the lock.
  def with_youtube_publish_lock(&block)
    try_advisory_lock(AdvisoryLocks::FEED_YOUTUBE_PUBLISHING_ADVISORY_LOCK_TYPE, &block)
  end

  private

  # Settings are only applied once assigned, so other saves skip them.
  def apply_youtube_settings
    @youtube_settings&.apply
  end

  def youtube_settings_must_be_valid
    errors.add(:youtube_settings, :invalid) if @youtube_settings && !@youtube_settings.valid?
  end

  # A later save of this feed starts from the saved settings.
  def clear_youtube_settings
    @youtube_settings = nil
  end
end
