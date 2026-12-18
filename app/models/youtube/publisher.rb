# frozen_string_literal: true

module Youtube
  # Brings a feed's videos on YouTube in line with its episodes: queues
  # uploads, makes a video visible when its episode is released, keeps its
  # details and thumbnail current, and makes it private when its episode
  # leaves the feed.
  #
  # Nothing here waits on YouTube. What goes wrong with a video is recorded
  # on its row, and the rest carry on, so a run never fails for one of them.
  class Publisher
    STALLED_AFTER = 2.minutes
    # In case YouTube doesn't list a new video straight away
    MISSING_GRACE = 15.minutes
    CLEARED = {last_error: nil, error_count: 0, retry_after: nil}.freeze
    # A video in one of these is no longer up, so there is nothing to hide
    GONE = %w[deleted failed rejected].freeze
    # Why YouTube won't take an image, which trying again doesn't change
    THUMBNAIL_REFUSALS = {
      "forbidden" => :forbidden,
      "invalidImage" => :invalid_image,
      "mediaBodyRequired" => :invalid_image,
      "uploadTooLarge" => :too_large
    }.freeze

    attr_reader :feed, :binding, :config, :credential

    def initialize(feed)
      @feed = feed
      @binding = feed.youtube_channel_feed_binding
      @config = feed.youtube_config
      @credential = binding.credential
    end

    # Do what YouTube has to be asked for, and mark where that leaves each
    # episode's video
    def publish!
      update_youtube
      mark_deliveries!

      videos
    end

    # The feed's episodes with a video on its channel, or due one
    def episodes
      @episodes ||= load_episodes
    end

    # The feed's videos on its channel, not counting any that were replaced
    def videos
      episodes.filter_map(&:video)
    end

    # Bring each episode's delivery status in line with where its video
    # stands. Returns the episodes the pipeline has to come back for.
    def mark_deliveries!
      episodes.each(&:sync_delivery_status!)
      unfinished
    end

    # Episodes with a video the publishing pipeline has to come back for
    def unfinished
      episodes.select(&:unfinished?)
    end

    # Start a new upload in place of an episode's video, which stays as it
    # is on YouTube until the new one is live. Nothing happens without a file.
    def replace!(episode)
      return if episode.source.nil?

      video = episode.video
      replacement = Youtube::Video.transaction do
        if video&.video_id.present?
          # one that YouTube failed, rejected or lost has nothing left to hide
          hidden = episode.error_state? ? Time.current : video.archived_at
          video.update!(superseded_at: Time.current, archived_at: hidden)
        else
          video&.destroy!
        end

        Youtube::Video.create_for!(episode.feeder_episode, feed)
      end

      episode.reload
      Youtube::UploadVideoJob.perform_later(replacement)
      replacement
    end

    private

    def update_youtube
      restart_uploads
      replace_outdated
      start_uploads
      check_processing
      sync_videos
      retire_replaced
    rescue Youtube::Credential::RevokedError
      Rails.logger.warn("YouTube credential needs reconnecting", feed_id: feed.id, youtube_credential_id: credential.id)
    end

    def api
      @api ||= credential.api
    end

    def channel_id
      binding.channel_id
    end

    # Everything the episodes need is loaded in a few queries, however many
    # videos the feed has
    def load_episodes
      adopt_videos

      videos = Youtube::Video.where(feed_id: feed.id, channel_id: channel_id)
        .merge(Youtube::Video.current.or(Youtube::Video.showing))
        .includes(:episode).order(:id).to_a
      current, replaced = videos.partition { |video| video.superseded_at.nil? }
      current = current.index_by(&:episode_id)
      replaced = replaced.group_by(&:episode_id)

      candidates = upload_candidates
      feeder_episodes = (videos.map(&:episode) + candidates).uniq
      ActiveRecord::Associations::Preloader.new(records: feeder_episodes, associations: %i[youtube_config ready_preview_image]).call
      ids = feeder_episodes.map(&:id)
      statuses = Youtube::EpisodeDeliveryStatus.latest(ids, channel_id: channel_id).index_by(&:episode_id)
      logs = Youtube::SyncLog.episodes.where(feeder_id: ids, external_show_id: channel_id).index_by(&:feeder_id)
      live = live_episode_ids(ids)
      scheduled = scheduled_episode_ids(ids)
      due = candidates.map(&:id).to_set

      feeder_episodes.map do |episode|
        Youtube::Episode.new(
          feeder_episode: episode,
          feed: feed,
          video: current[episode.id],
          replaced: replaced[episode.id] || [],
          delivery_status: statuses[episode.id],
          sync_log: logs[episode.id],
          live: live.include?(episode.id),
          scheduled: scheduled.include?(episode.id),
          candidate: due.include?(episode.id)
        )
      end
    end

    # Episodes due a video that have none on the channel. Scheduled
    # episodes upload ahead of time, so YouTube has processed the video by
    # the release. The soonest release goes first.
    def upload_candidates
      return [] if config.publish_after.nil?

      taken = Youtube::Video.current.where(channel_id: channel_id).select(:episode_id)
      feed.episodes.includes(:uncut, :contents)
        .where(medium: %i[video passthru])
        .where("episodes.published_at > ?", config.publish_after)
        .where.not(id: taken)
        .reorder(published_at: :asc)
        .select(&:youtube_source)
    end

    # Released episodes in the feed, however many of them its RSS displays
    def live_episode_ids(ids)
      ::Episode.in_feed(feed).where(id: ids).pluck(:id).to_set
    end

    # Episodes in the feed with a release time, which may be still to come
    def scheduled_episode_ids(ids)
      feed.episodes.where(id: ids).where.not(published_at: nil).pluck(:id).to_set
    end

    # Videos an earlier connection to the channel uploaded for this podcast
    # belong to this feed now.
    def adopt_videos
      Youtube::Video
        .where(channel_id: channel_id, episode_id: ::Episode.with_deleted.where(podcast_id: feed.podcast_id).select(:id))
        .where("feed_id IS DISTINCT FROM ? OR credential_id IS DISTINCT FROM ?", feed.id, credential.id)
        .update_all(feed_id: feed.id, credential_id: credential.id)
    end

    # An upload that feeder stopped is dropped once the episode has another
    # file, which gets an upload of its own, and goes again once what
    # stopped it has changed
    def restart_uploads
      episodes.each do |episode|
        video = episode.video
        next unless video && video.video_id.blank? && video.failure_reason.present?

        if !episode.source_current?
          episode.drop_upload!
        elsif episode.fixed?
          video.update!(failure_reason: nil, **CLEARED)
          Youtube::UploadVideoJob.perform_later(video)
        end
      end
    end

    def replace_outdated
      episodes.each { |episode| replace!(episode) if episode.replace_outdated? }
    end

    def start_uploads
      episodes.each do |episode|
        next unless episode.video.nil? && episode.candidate?

        video = Youtube::Video.create_for!(episode.feeder_episode, feed)
        episode.reload
        Youtube::UploadVideoJob.perform_later(video)
      rescue ActiveRecord::RecordNotUnique
        # another run queued it first
        episode.reload
      end

      enqueue_stalled_uploads
    end

    # Uploads whose job was lost, or whose wait is over
    def enqueue_stalled_uploads
      stalled = videos.select do |video|
        video.uploadable? && !video.waiting? && !video.owned? && video.updated_at < STALLED_AFTER.ago
      end

      stalled.first(Youtube::UploadVideoJob.max_uploads * 2).each { |video| Youtube::UploadVideoJob.perform_later(video) }
    end

    # Ask YouTube, in one call, about the videos it was still processing
    def check_processing
      processing = episodes.select { |episode| episode.processing? && !episode.video.waiting? }
      return if processing.empty? || quota_exhausted?

      found = api.videos(processing.map { |episode| episode.video.video_id })
      processing.each do |episode|
        video = episode.video
        resource = found[video.video_id]
        episode.record_remote(resource) if resource || video.uploaded_at.nil? || video.uploaded_at < MISSING_GRACE.ago
      end
    rescue Youtube::ApiError => error
      Youtube::Quota.exhaust!(:queries) if error.quota?
      expire_token if error.unauthorized?
      Rails.logger.error("Unable to check YouTube videos", feed_id: feed.id, error: error.description)
    rescue Youtube::Oauth::Error => error
      Rails.logger.error("Unable to check YouTube videos", feed_id: feed.id, error: error.message)
    end

    def sync_videos
      episodes.each do |episode|
        video = episode.video
        next if video.nil? || video.video_id.blank? || video.waiting?

        sync(episode)
        forget_retry(video)
      rescue Youtube::ApiError => error
        record_error(episode, video, error)
      rescue Youtube::Oauth::Error => error
        # no token, so there is nothing to try the other videos with
        video.retry_later!(error.message)
        break
      end
    end

    # Each call is one the episode lists as work, so a run does what the
    # pipeline came back for
    def sync(episode)
      set_thumbnail(episode) if episode.sync_work.include?(:thumbnail)
      go_live(episode) if episode.sync_work.include?(:go_live)

      work = episode.sync_work
      return if work.include?(:go_live)
      return if work.include?(:details) && !update_remote(episode, details: true)

      add_to_playlist(episode) if work.include?(:playlist)
      archive(episode) if work.include?(:archive)
    end

    # A thumbnail never holds a video back. An image that YouTube refuses is
    # left alone until it changes, and any other failure is tried again later.
    def set_thumbnail(episode)
      video = episode.video
      return if wait_for_quota?(video)

      image = episode.thumbnail
      api.set_thumbnail(video.video_id, read_image(image), content_type: "image/#{image.format}")
      video.update!(thumbnail_digest: episode.thumbnail_digest, thumbnail_error: nil)
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      refuse_thumbnail(episode, :missing)
    rescue Aws::S3::Errors::ServiceError, Seahorse::Client::NetworkingError => error
      episode.video.retry_later!(error.message)
    rescue Youtube::ApiError => error
      refusal = THUMBNAIL_REFUSALS[error.reason]
      refusal ? refuse_thumbnail(episode, refusal) : record_error(episode, episode.video, error)
    end

    def refuse_thumbnail(episode, refusal)
      message = I18n.t(refusal, scope: "youtube.thumbnails.errors")
      episode.video.update!(thumbnail_digest: episode.thumbnail_digest, thumbnail_error: message)
    end

    # The image's file, as it was copied to storage
    def read_image(image)
      ApplicationJob.s3_client.get_object(bucket: ENV["FEEDER_STORAGE_BUCKET"], key: image.path).body.read
    end

    # The privacy chosen for the episode, or else its feed, applies when a
    # video goes live, and not to one that already has
    def go_live(episode)
      video = episode.video
      privacy = episode.live_privacy
      details = episode.details_changed?

      if episode.privacy_status != privacy || details
        return unless update_remote(episode, privacy: privacy, details: details)
      end

      video.update!(published_at: video.published_at || Time.current, archived_at: nil, **CLEARED)
    end

    # The feed's on_unpublish choice is the consent to this privacy change
    def archive(episode)
      if episode.privacy_status != "private"
        return unless update_remote(episode, privacy: "private")
      end

      episode.video.update!(archived_at: Time.current, **CLEARED)
    end

    # A replaced video stays up until the one that replaced it is live, or
    # its episode leaves the feed. Replacing it was the consent to hide it.
    def retire_replaced
      replaced = episodes.flat_map { |episode| episode.replaced.map { |video| [episode, video] } }

      replaced.each do |episode, video|
        next if video.waiting?

        retire(episode, video) if episode.retire_work
        forget_retry(video)
      rescue Youtube::ApiError => error
        record_error(episode, video, error)
      rescue Youtube::Oauth::Error => error
        video.retry_later!(error.message)
        break
      end
    end

    # A call that failed no longer needs making, so nothing waits on it
    def forget_retry(video)
      video.update!(**CLEARED) if video.retry_after&.past?
    end

    def retire(episode, video)
      return if wait_for_quota?(video)

      current = api.videos([video.video_id])[video.video_id]
      status = current&.dig("status") || {}
      if current && !GONE.include?(status["uploadStatus"]) && status["privacyStatus"] != "private"
        api.update_video(episode.metadata.status_body(current, privacy_status: "private"))
      end

      remove_from_playlist(video)
      retired(video)
    end

    def retired(video)
      video.update!(archived_at: Time.current, **CLEARED)
    end

    def remove_from_playlist(video)
      return if video.playlist_item_id.blank?

      api.remove_from_playlist(video.playlist_item_id)
      video.update!(playlist_item_id: nil, playlist_id: nil)
    rescue Youtube::ApiError => error
      raise unless error.reason == "playlistItemNotFound"

      video.update!(playlist_item_id: nil, playlist_id: nil)
    end

    # One update for everything that differs. Without a privacy to set, the
    # video keeps the one it has on YouTube. False when nothing was sent.
    def update_remote(episode, privacy: nil, details: false)
      video = episode.video
      return false if wait_for_quota?(video)

      current = api.videos([video.video_id])[video.video_id]
      episode.record_remote(current)
      return false if episode.error_state? || episode.processing?

      privacy ||= episode.privacy_status
      meta = episode.metadata
      body = details ? meta.update_body(current, privacy_status: privacy) : meta.status_body(current, privacy_status: privacy)
      updated = current.deep_merge(api.update_video(body).slice("snippet", "status"))
      updated["status"] = (updated["status"] || {}).merge("privacyStatus" => privacy)

      episode.record_remote(updated)
      video.update!(metadata_digest: details ? meta.digest : video.metadata_digest, **CLEARED)
      true
    end

    # A video in another playlist than the one chosen now is moved
    def add_to_playlist(episode)
      video = episode.video
      return if wait_for_quota?(video)

      playlist_id = episode.playlist_id
      remove_from_playlist(video)
      video.update!(playlist_item_id: api.add_to_playlist(playlist_id, video.video_id), playlist_id: playlist_id, **CLEARED)
    rescue Youtube::ApiError => error
      raise unless error.reason == "videoAlreadyInPlaylist"

      video.update!(playlist_item_id: api.playlist_item_id(playlist_id, video.video_id), playlist_id: playlist_id, **CLEARED)
    end

    def record_error(episode, video, error)
      if error.quota?
        video.update!(last_error: error.description, retry_after: Youtube::Quota.exhaust!(:queries))
      elsif error.reason == "videoNotFound"
        video.superseded_at.present? ? retired(video) : episode.record_remote(nil)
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

    # Put a call off until the quota resets
    def wait_for_quota?(video)
      return false unless quota_exhausted?

      video.update!(retry_after: Youtube::Quota.exhausted_until(:queries)) unless video.waiting?
      true
    end
  end
end
