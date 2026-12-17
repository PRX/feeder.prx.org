# frozen_string_literal: true

module Youtube
  # Looks again at what feeder keeps from YouTube, to find videos that were
  # deleted or changed there and channels whose connection stopped working.
  # YouTube's developer policies give stored API data 30 days before it
  # must be refreshed or deleted.
  class Recheck
    STALE_AFTER = 25.days
    EXPIRES_AFTER = 30.days
    # The most videos of one channel looked at in a run, at 50 to a call
    MAX_VIDEOS = 500
    RECHECKED = %w[ready published archived failed rejected missing].freeze

    attr_reader :credential

    # Called by say_when, once a day
    def self.run!(_opts = {})
      return unless Youtube.configured?

      Youtube::Credential.active.find_each { |credential| new(credential).run }
      forget_expired
    end

    # A snapshot that could not be refreshed in time is deleted
    def self.forget_expired
      Youtube::Video.where.not(api_response: nil)
        .where("last_checked_at IS NULL OR last_checked_at < ?", EXPIRES_AFTER.ago)
        .update_all(api_response: nil)
    end

    def initialize(credential)
      @credential = credential
    end

    def run
      return if Youtube::Quota.exhausted?(:queries)

      # reading the channel also finds out whether the grant still works
      credential.refresh_channel!
      recheck_videos
    rescue Youtube::Credential::RevokedError
      Rails.logger.warn("YouTube credential needs reconnecting", youtube_credential_id: credential.id)
    rescue Youtube::ApiError => error
      Youtube::Quota.exhaust!(:queries) if error.quota?
      Rails.logger.error("YouTube recheck failed", youtube_credential_id: credential.id, error: error.description)
    rescue => error
      Rails.logger.error("YouTube recheck failed", youtube_credential_id: credential.id, error: error.message)
      NewRelic::Agent.notice_error(error) unless error.is_a?(Youtube::Oauth::Error)
    end

    private

    def recheck_videos
      videos = stale_videos
      return if videos.empty?

      found = credential.api.videos(videos.map(&:video_id))
      videos.each { |video| video.record_remote(found[video.video_id]) }
    end

    # The longest unchecked first
    def stale_videos
      credential.videos.where(status: RECHECKED).where.not(video_id: nil)
        .where("last_checked_at IS NULL OR last_checked_at < ?", STALE_AFTER.ago)
        .order(Arel.sql("last_checked_at ASC NULLS FIRST"), :id)
        .limit(MAX_VIDEOS).to_a
    end
  end
end
