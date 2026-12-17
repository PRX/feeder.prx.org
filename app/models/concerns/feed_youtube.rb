require "active_support/concern"

module FeedYoutube
  extend ActiveSupport::Concern

  included do
    include AdvisoryLocks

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

  # The pipeline and the sweep both publish a feed's videos, one at a time
  def with_youtube_lock(&block)
    with_advisory_lock(AdvisoryLocks::FEED_YOUTUBE_ADVISORY_LOCK_TYPE, &block)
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
