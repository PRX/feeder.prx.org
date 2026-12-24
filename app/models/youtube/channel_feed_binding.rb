# frozen_string_literal: true

module Youtube
  # The YouTube channel a feed's video episodes are published to, through one
  # of its PRX account's credentials.
  class ChannelFeedBinding < ApplicationRecord
    belongs_to :feed
    belongs_to :credential, class_name: "Youtube::Credential", inverse_of: :channel_feed_bindings

    validates :feed_id, uniqueness: true
    validates :channel_id, presence: true
    validate :feed_must_support_youtube
    validate :credential_belongs_to_podcast_account
    validate :channel_is_unused_in_podcast

    before_validation :set_channel_id

    def playlist_url
      "https://www.youtube.com/playlist?list=#{playlist_id}" if playlist_id.present?
    end

    private

    # The channel stays on the binding, and on the videos published through it
    def set_channel_id
      self.channel_id = credential.channel_id if credential && (channel_id.blank? || credential_id_changed?)
    end

    def feed_must_support_youtube
      errors.add(:feed, :not_connectable) unless feed&.youtube_connectable?
    end

    def credential_belongs_to_podcast_account
      return unless credential && feed&.podcast

      errors.add(:credential, :wrong_account) if credential.account_id != feed.podcast.account_id
    end

    # Two feeds publishing an episode to one channel would upload it twice
    def channel_is_unused_in_podcast
      return unless feed&.podcast && channel_id.present?

      other = self.class.where(channel_id: channel_id, feed_id: feed.podcast.feeds.select(:id)).where.not(feed_id: feed.id).first
      errors.add(:credential, :channel_taken, label: other.feed.label) if other
    end
  end
end
