# frozen_string_literal: true

module Youtube
  # Brings a feed's videos on YouTube in line with its episodes: queues
  # uploads, makes a video visible when its episode is released, keeps its
  # details current, and makes it private when its episode leaves the feed.
  #
  # Nothing here waits on YouTube. What goes wrong with a video is recorded
  # on its row, and the rest carry on, so a run never fails for one of them.
  class Publisher
    UNFINISHED = %w[pending uploading processing ready].freeze
    # A replaced video in one of these may still be showing on YouTube
    SHOWING = %w[processing ready published].freeze
    STALLED_AFTER = 2.minutes
    # In case YouTube doesn't list a new video straight away
    MISSING_GRACE = 15.minutes
    # How long the sweep returns to a feed for a call that failed
    RETRIED_FOR = 1.day
    CLEARED = {last_error: nil, error_count: 0, retry_after: nil}.freeze

    attr_reader :feed, :binding, :config, :credential

    # Called by say_when, to carry on with videos between publishes
    def self.sweep!(_opts = {})
      return unless Youtube.configured?

      Feed.where(id: unfinished_feed_ids).find_each do |feed|
        new(feed).publish! if feed.publish_youtube?
      rescue => error
        Rails.logger.error("YouTube sweep failed", feed_id: feed.id, error: error.message)
        NewRelic::Agent.notice_error(error)
      end
    end

    # Feeds with videos on their way, or with a failed call to try again
    def self.unfinished_feed_ids
      unfinished = Youtube::Video.current.where(status: UNFINISHED)
      unfinished.or(Youtube::Video.where(retry_after: RETRIED_FOR.ago..)).distinct.pluck(:feed_id).compact
    end

    def initialize(feed)
      @feed = feed
      @binding = feed.youtube_channel_feed_binding
      @config = feed.youtube_config
      @credential = binding.credential
      @metadata = {}
    end

    def publish!
      feed.with_youtube_lock do
        adopt_videos
        recheck_failures
        replace_outdated
        queue_uploads
        enqueue_stalled_uploads
        check_processing
        sync_videos
        retire_replaced
      end

      videos
    rescue Youtube::Credential::RevokedError
      Rails.logger.warn("YouTube credential needs reconnecting", feed_id: feed.id, youtube_credential_id: credential.id)
      videos
    end

    # The feed's videos on its channel, not counting any that were replaced
    def videos
      @videos ||= Youtube::Video.current.where(feed_id: feed.id, channel_id: binding.channel_id).includes(:episode).order(:id).to_a
    end

    # Start a new upload in place of a video, which stays as it is on
    # YouTube until the new one is live. Nothing happens without a file.
    def replace!(video)
      return if video.episode.youtube_source.nil?

      replacement = Youtube::Video.transaction do
        video.video_id.present? ? video.update!(superseded_at: Time.current) : video.destroy!
        Youtube::Video.create_for!(video.episode, feed)
      end

      Youtube::UploadVideoJob.perform_later(replacement)
      replacement
    end

    private

    def api
      @api ||= credential.api
    end

    # Videos an earlier connection to the channel uploaded for this podcast
    # belong to this feed now.
    def adopt_videos
      Youtube::Video
        .where(channel_id: binding.channel_id, episode_id: Episode.with_deleted.where(podcast_id: feed.podcast_id).select(:id))
        .where("feed_id IS DISTINCT FROM ? OR credential_id IS DISTINCT FROM ?", feed.id, credential.id)
        .update_all(feed_id: feed.id, credential_id: credential.id)
    end

    # An upload that failed is tried again once what stopped it has changed
    def recheck_failures
      videos.select { |video| video.failed? && video.video_id.blank? }.each do |video|
        if video.source.nil?
          # the episode has a new file, which gets an upload of its own
          video.destroy!
          videos.delete(video)
        elsif fixed?(video)
          video.update!(status: :pending, failure_reason: nil, **CLEARED)
          Youtube::UploadVideoJob.perform_later(video)
        end
      end
    end

    # Only for what feeder checks itself, before YouTube is sent anything
    def fixed?(video)
      case video.failure_reason
      when "invalidMetadata" then metadata(video).problems.empty?
      when "tooLong" then long_uploads?
      else false
      end
    end

    # The channel may have been verified since an upload was refused
    def long_uploads?
      return @long_uploads if defined?(@long_uploads)

      credential.refresh_channel! unless credential.long_uploads?
      @long_uploads = credential.long_uploads?
    rescue Youtube::ApiError, Youtube::Oauth::Error
      @long_uploads = false
    end

    # A new file is uploaded when the feed says to, or when the old one
    # never made it onto YouTube
    def replace_outdated
      outdated = videos.select { |video| video.outdated? && (config.on_media_change_replace? || video.failed? || video.rejected?) }
      return if outdated.empty?

      scheduled = scheduled_episode_ids(outdated.map(&:episode_id))
      outdated.each do |video|
        replacement = replace!(video) if scheduled.include?(video.episode_id)
        videos[videos.index(video)] = replacement if replacement
      end
    end

    # Scheduled episodes upload ahead of time, so YouTube has processed the
    # video by the release. The soonest release goes first.
    def queue_uploads
      videos # loaded first, so the new ones are only added once

      upload_candidates.each do |episode|
        video = Youtube::Video.create_for!(episode, feed)
        videos << video
        Youtube::UploadVideoJob.perform_later(video)
      rescue ActiveRecord::RecordNotUnique
        # another run queued it first
      end
    end

    def upload_candidates
      return [] if config.publish_after.nil?

      taken = Youtube::Video.current.where(channel_id: binding.channel_id).select(:episode_id)
      feed.episodes.includes(:uncut, :contents)
        .where(medium: %i[video passthru])
        .where("episodes.published_at > ?", config.publish_after)
        .where.not(id: taken)
        .reorder(published_at: :asc)
        .select(&:youtube_source)
    end

    # Uploads whose job was lost, or whose wait is over
    def enqueue_stalled_uploads
      stalled = videos.select do |video|
        video.uploadable? && !video.waiting? && !video.leased? && video.updated_at < STALLED_AFTER.ago
      end

      stalled.first(Youtube::UploadVideoJob.max_uploads * 2).each { |video| Youtube::UploadVideoJob.perform_later(video) }
    end

    # Ask YouTube, in one call, about the videos it was still processing
    def check_processing
      processing = videos.select { |video| video.processing? && video.video_id.present? && !video.waiting? }
      return if processing.empty? || quota_exhausted?

      found = api.videos(processing.map(&:video_id))
      processing.each do |video|
        resource = found[video.video_id]
        video.record_remote(resource) if resource || video.uploaded_at.nil? || video.uploaded_at < MISSING_GRACE.ago
      end
    rescue Youtube::ApiError => error
      Youtube::Quota.exhaust!(:queries) if error.quota?
      expire_token if error.unauthorized?
      Rails.logger.error("Unable to check YouTube videos", feed_id: feed.id, error: error.description)
    rescue Youtube::Oauth::Error => error
      Rails.logger.error("Unable to check YouTube videos", feed_id: feed.id, error: error.message)
    end

    def sync_videos
      uploaded = videos.select { |video| video.video_id.present? }
      episode_ids = uploaded.map(&:episode_id)
      live = live_episode_ids(episode_ids)
      scheduled = scheduled_episode_ids(episode_ids)

      uploaded.each do |video|
        next if video.waiting?

        sync(video, live.include?(video.episode_id), scheduled.include?(video.episode_id))
      rescue Youtube::ApiError => error
        record_error(video, error)
      rescue Youtube::Oauth::Error => error
        # no token, so there is nothing to try the other videos with
        video.retry_later!(error.message)
        break
      end
    end

    # Released episodes in the feed, however many of them its RSS displays
    def live_episode_ids(ids)
      Episode.in_feed(feed).where(id: ids).pluck(:id).to_set
    end

    # Episodes in the feed with a release time, which may be still to come
    def scheduled_episode_ids(ids)
      feed.episodes.where(id: ids).where.not(published_at: nil).pluck(:id).to_set
    end

    def sync(video, live, scheduled)
      if live
        go_live(video) if video.ready? || video.archived?
        keep_current(video) if video.published?
      elsif video.published? || video.ready?
        if video.privacy_status == "private"
          # nothing to hide, and a video uploaded ahead waits for its release
          archive(video) unless video.ready? && scheduled
        elsif config.on_unpublish_make_private?
          archive(video)
        end
      end
    end

    # The feed's privacy choice applies when a video goes live, and not to
    # one that already has
    def go_live(video)
      privacy = config.privacy_status
      details = details_changed?(video)

      if video.privacy_status != privacy || details
        return unless update_remote(video, privacy: privacy, details: details)
      end

      video.update!(status: :published, published_at: video.published_at || Time.current, archived_at: nil, **CLEARED)
    end

    def keep_current(video)
      return if details_changed?(video) && !update_remote(video, details: true)

      add_to_playlist(video)
    end

    # The feed's on_unpublish choice is the consent to this privacy change
    def archive(video)
      if video.privacy_status != "private"
        return unless update_remote(video, privacy: "private")
      end

      video.update!(status: :archived, archived_at: Time.current, **CLEARED)
    end

    # A replaced video stays up until the one that replaced it is live, or
    # its episode leaves the feed. Replacing it was the consent to hide it.
    def retire_replaced
      replaced = Youtube::Video.replaced.where(feed_id: feed.id, channel_id: binding.channel_id, status: SHOWING).order(:id).to_a
      return if replaced.empty?

      live = live_episode_ids(replaced.map(&:episode_id))
      current = videos.index_by(&:episode_id)

      replaced.each do |video|
        next if video.waiting?

        gone = !live.include?(video.episode_id) && config.on_unpublish_make_private?
        retire(video) if gone || current[video.episode_id]&.published?
      rescue Youtube::ApiError => error
        record_error(video, error)
      rescue Youtube::Oauth::Error => error
        video.retry_later!(error.message)
        break
      end
    end

    def retire(video)
      if video.privacy_status != "private"
        return unless update_remote(video, privacy: "private")
      end

      remove_from_playlist(video)
      video.update!(status: :archived, archived_at: Time.current, **CLEARED)
    end

    def remove_from_playlist(video)
      return if video.playlist_item_id.blank?

      api.remove_from_playlist(video.playlist_item_id)
      video.update!(playlist_item_id: nil)
    rescue Youtube::ApiError => error
      raise unless error.reason == "playlistItemNotFound"

      video.update!(playlist_item_id: nil)
    end

    # One update for everything that differs. Without a privacy to set, the
    # video keeps the one it has on YouTube. False when nothing was sent.
    def update_remote(video, privacy: nil, details: false)
      return false if wait_for_quota?(video)

      current = api.videos([video.video_id])[video.video_id]
      video.record_remote(current)
      return false if video.missing? || video.failed? || video.rejected?

      privacy ||= video.privacy_status
      meta = metadata(video)
      body = details ? meta.update_body(current, privacy_status: privacy) : meta.status_body(current, privacy_status: privacy)
      updated = api.update_video(body)

      video.update!(
        privacy_status: privacy,
        metadata_digest: details ? meta.digest : video.metadata_digest,
        api_response: current.merge(updated.slice("snippet", "status")),
        **CLEARED
      )
      true
    end

    # Details that feeder may not shorten stay as they are on YouTube
    def details_changed?(video)
      meta = metadata(video)
      meta.digest != video.metadata_digest && meta.problems.empty?
    end

    def add_to_playlist(video)
      return if binding.playlist_id.blank? || video.playlist_item_id.present? || wait_for_quota?(video)

      video.update!(playlist_item_id: api.add_to_playlist(binding.playlist_id, video.video_id), **CLEARED)
    rescue Youtube::ApiError => error
      raise unless error.reason == "videoAlreadyInPlaylist"

      video.update!(playlist_item_id: api.playlist_item_id(binding.playlist_id, video.video_id), **CLEARED)
    end

    def record_error(video, error)
      if error.quota?
        video.update!(last_error: error.description, retry_after: Youtube::Quota.exhaust!(:queries))
      elsif error.reason == "videoNotFound"
        video.record_remote(nil)
      else
        expire_token if error.unauthorized?
        video.retry_later!(error.description)
      end
    end

    # Google refused the token, so the next call gets a new one
    def expire_token
      credential.expire_access_token!
      @api = nil
    end

    def quota_exhausted?
      Youtube::Quota.exhausted?(:queries)
    end

    # Put a call off until the quota resets, when the sweep comes back
    def wait_for_quota?(video)
      return false unless quota_exhausted?

      video.update!(retry_after: Youtube::Quota.exhausted_until(:queries)) unless video.waiting?
      true
    end

    def metadata(video)
      @metadata[video.id] ||= Youtube::Metadata.new(video.episode, feed)
    end
  end
end
