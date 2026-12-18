# frozen_string_literal: true

module Youtube
  # What the episode form shows for an episode's video on a feed's channel.
  # It is read from feeder's own records, and never from YouTube.
  class EpisodeStatus
    IN_PROGRESS = %i[pending uploading processing].freeze
    # A new upload can be asked for: of a new file, or of one that failed
    REPLACEABLE = %i[outdated missing failed too_long].freeze
    # Statuses with a line of explanation
    HINTED = %i[archived disconnected incomplete missing not_publishable outdated waiting_for_quota].freeze

    attr_reader :episode, :feed, :youtube_episode

    delegate :video, to: :youtube_episode

    # One for each feed whose channel has, or is due, a video of the episode
    def self.for_episode(episode)
      return [] unless Youtube.enabled_for?(episode.podcast_id)

      feeds = episode.feeds.to_a | episode.youtube_videos.current.filter_map(&:feed)
      feeds.select { |feed| feed.youtube_channel_feed_binding && feed.youtube_config }
        .map { |feed| new(episode, feed) }
        .select(&:shown?)
    end

    def initialize(episode, feed)
      @episode = episode
      @feed = feed
      @youtube_episode = Youtube::Episode.new(feeder_episode: episode, feed: feed)
    end

    def shown?
      video.present? || (config.publish_enabled? && episode.video_media? && episode.feeds.include?(feed))
    end

    def status
      @status ||= video ? video_status : episode_status
    end

    # Worth asking about again soon
    def in_progress?
      IN_PROGRESS.include?(status)
    end

    def url
      youtube_episode.url
    end

    def privacy
      youtube_episode.privacy_status if url
    end

    def checked_at
      youtube_episode.checked_at
    end

    def replaceable?
      REPLACEABLE.include?(status) && episode.youtube_source.present? && feed.publish_youtube? && episode.feeds.include?(feed)
    end

    # The video being replaced, while it may still be the one on YouTube
    def replaced_video
      youtube_episode.replaced.max_by(&:superseded_at) if video
    end

    def hint
      if status == :archived && youtube_episode.published?
        :private_on_youtube
      elsif HINTED.include?(status)
        status
      elsif status == :ready && youtube_episode.privacy_status == "private"
        :ready
      end
    end

    # The last thing that went wrong, when it still stands
    def error
      video&.last_error.presence
    end

    # Why the upload was stopped, or YouTube's own word for why it failed
    def failure_reason
      youtube_episode.failure_reason if status == :failed && error.nil?
    end

    def rejection_reason
      youtube_episode.rejection_reason if status == :rejected
    end

    # Why a change to the episode's details wasn't sent to YouTube
    def details_problem
      return unless url && !youtube_episode.outdated?

      meta = youtube_episode.metadata
      meta.problem_message if meta.digest != video.metadata_digest && meta.problems.any?
    end

    # Whether a plain text description written for the episode would get it going
    def description_fixable?
      (details_problem.present? || video&.failure_reason == "invalidMetadata") && youtube_episode.metadata.description_problem?
    end

    # Why YouTube would not take the episode's thumbnail, until it changes
    def thumbnail_error
      return if video&.thumbnail_error.blank?

      video.thumbnail_error if video.thumbnail_digest == youtube_episode.thumbnail_digest
    end

    # YouTube isn't told where the breaks are, so they are placed by hand
    def ad_breaks
      url ? video.ad_breaks : []
    end

    def removed_sections
      url ? video.removed_sections : []
    end

    private

    def config
      feed.youtube_config
    end

    def video_status
      state = youtube_episode.status

      if state == :failed
        (video.failure_reason == "tooLong") ? :too_long : :failed
      elsif state == :rejected || state == :missing
        state
      elsif video.uploadable?
        upload_status
      elsif youtube_episode.outdated?
        :outdated
      elsif state == :ready && episode.published? && Youtube::Quota.exhausted?(:queries)
        :waiting_for_quota
      elsif state == :published && youtube_episode.privacy_status == "private" && youtube_episode.live_privacy != "private"
        # made private on YouTube itself, which feeder leaves alone
        :archived
      else
        state
      end
    end

    def upload_status
      if disconnected?
        :disconnected
      elsif video.upload_session_uri.blank? && Youtube::Quota.exhausted?(:uploads)
        :waiting_for_quota
      else
        youtube_episode.status
      end
    end

    def episode_status
      if disconnected?
        :disconnected
      elsif episode.published_at.nil?
        :not_published
      elsif config.publish_after.nil? || episode.published_at <= config.publish_after
        :not_publishable
      elsif episode.youtube_source.nil?
        :incomplete
      else
        :pending
      end
    end

    def disconnected?
      !feed.youtube_channel_feed_binding.credential&.active?
    end
  end
end
