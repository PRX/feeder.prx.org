# frozen_string_literal: true

module Youtube
  # How a feed's video episodes are published to its YouTube channel.
  class Config < ApplicationRecord
    PRIVACY_STATUSES = %w[public unlisted private].freeze

    belongs_to :feed, inverse_of: :youtube_config

    # What happens to a video when its episode leaves the feed
    enum :on_unpublish, %w[make_private leave].to_enum_h, prefix: true, validate: {allow_nil: true}
    # What happens to a video when its episode's media is replaced
    enum :on_media_change, %w[flag replace].to_enum_h, prefix: true, validate: true

    validates :feed_id, uniqueness: true
    validates :privacy_status, inclusion: {in: PRIVACY_STATUSES}, allow_nil: true

    # YouTube requires that the user chooses a video's privacy, and consents
    # to any change feeder makes to it
    validates :privacy_status, :on_unpublish, presence: true, if: :publish_enabled?

    before_save :reset_publish_after, if: :publishing_started?

    # Videos are published in their own job, which RSS never waits on
    def sync_blocks_rss
      false
    end

    # Only episodes released from now on are published, not the back catalog
    def reset_publish_after
      self.publish_after = Time.current
    end

    private

    def publishing_started?
      publish_enabled? && (publish_enabled_changed? || publish_after.nil?)
    end
  end
end
