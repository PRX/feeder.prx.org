# frozen_string_literal: true

module Youtube
  # An episode's video on a channel, as feeder's integrations keep track of
  # one: how far it has got on the delivery status, its id and what YouTube
  # last said of it on the sync log. What an upload needs to carry on is on
  # the Youtube::Video.
  #
  # Nothing here asks YouTube anything.
  class Episode < Integrations::Base::Episode
    STATUSES = %i[pending uploading processing ready published archived failed rejected missing].freeze
    # Nothing more happens to these without a new upload
    ERRORS = %i[failed rejected missing].freeze
    # Logged in place of a video that YouTube no longer returns
    NOT_FOUND = "notFound"

    attr_reader :feed, :channel_id

    # The publisher loads the records of many episodes at once and passes
    # them in. Anything left out is looked up when it is asked for.
    def initialize(feeder_episode:, feed: nil, channel_id: nil, **preloaded)
      @feeder_episode = feeder_episode
      @feed = feed
      @channel_id = channel_id || feed.youtube_channel_feed_binding.channel_id
      @preloaded = preloaded
      @loaded = {}
    end

    # Look everything up again
    def reload
      @preloaded = {}
      @loaded = {}
      @metadata = nil
      self
    end

    def binding
      feed.youtube_channel_feed_binding
    end

    def config
      feed.youtube_config
    end

    # The channel's grant still works
    def connected?
      !!binding.credential&.active?
    end

    # The episode's upload to the channel, not counting any it replaced
    def video
      load(:video) { feeder_episode.youtube_video(channel_id) }&.tap { |video| video.youtube_episode = self }
    end

    # Videos it replaced that may still be up on YouTube
    def replaced
      load(:replaced) { feeder_episode.youtube_videos.showing.where(channel_id: channel_id).order(:id).to_a }
        .select { |video| video.archived_at.nil? }
    end

    def delivery_status(with_default = false)
      status = load(:delivery_status) { Youtube::EpisodeDeliveryStatus.current(feeder_episode, channel_id: channel_id) }
      status || (Youtube::EpisodeDeliveryStatus.default_status(feeder_episode, channel_id: channel_id) if with_default)
    end

    def update_delivery_status(attrs)
      @loaded[:delivery_status] = Youtube::EpisodeDeliveryStatus.update_status(feeder_episode, attrs, channel_id: channel_id)
    end

    def delivery_statuses
      Youtube::EpisodeDeliveryStatus
        .where(episode_id: feeder_episode.id, youtube_channel_id: channel_id)
        .order(created_at: :desc, id: :desc)
    end

    def sync_log
      load(:sync_log) { Youtube::SyncLog.episodes.find_by(feeder_id: feeder_episode.id, external_show_id: channel_id) }
    end

    # What YouTube last said of the video. The log is of the last video to
    # reach YouTube, which a replacement on its way there isn't yet.
    def remote
      log = sync_log
      return {} unless log && video && log.external_id == video.video_id

      log.api_response || {}
    end

    def upload_status
      remote.dig("status", "uploadStatus")
    end

    def privacy_status
      remote.dig("status", "privacyStatus")
    end

    def rejection_reason
      remote.dig("status", "rejectionReason")
    end

    # Why feeder stopped the upload, or YouTube's own reason for failing it
    def failure_reason
      video&.failure_reason.presence || remote.dig("status", "failureReason")
    end

    def url
      video.url if video&.video_id.present? && !missing?
    end

    # Where the video stands, or nothing for an episode without one
    def status
      return unless video

      if video.video_id.blank?
        return :failed if video.failure_reason.present?

        video.upload_session_uri.present? ? :uploading : :pending
      elsif remote[NOT_FOUND] || upload_status == "deleted"
        :missing
      elsif upload_status == "failed"
        :failed
      elsif upload_status == "rejected"
        :rejected
      elsif delivery_status&.processing?
        :processing
      elsif video.archived_at.present?
        :archived
      elsif video.published_at.present?
        :published
      else
        :ready
      end
    end

    STATUSES.each do |name|
      define_method(:"#{name}?") { status == name }
    end

    def error_state?
      ERRORS.include?(status)
    end

    def synced_with_integration?
      !!delivery_status&.delivered?
    end

    def integration_new?
      sync_log.nil?
    end

    # Since when the video has had work left: the first status after it was
    # last delivered
    def undelivered_since
      statuses = delivery_statuses.reorder(nil)
      delivered_at = statuses.where(delivered: true).maximum(:created_at)
      statuses = statuses.where("created_at > ?", delivered_at) if delivered_at
      statuses.where(delivered: [false, nil]).minimum(:created_at)
    end

    # The file published to YouTube
    def source
      feeder_episode.youtube_source
    end

    # The delivery status is of the file the episode has now
    def source_current?
      current = source
      current.present? && current.url == delivery_status&.source_url
    end

    # The episode's file was replaced after its video went to YouTube
    def outdated?
      video&.video_id.present? && !source_current?
    end

    # Released in the feed, however many episodes its RSS displays
    def live?
      load(:live) { ::Episode.in_feed(feed).exists?(id: feeder_episode.id) }
    end

    # In the feed with a release time, which may be still to come
    def scheduled?
      load(:scheduled) { feed.episodes.where.not(published_at: nil).exists?(id: feeder_episode.id) }
    end

    # Due a video: released, or set to be, since the feed began publishing
    # to YouTube, with a video file that is ready
    def candidate?
      load(:candidate) do
        after = config.publish_after
        released = feeder_episode.published_at
        after.present? && released.present? && released > after && source.present? && feed.episodes.exists?(id: feeder_episode.id)
      end
    end

    # Released before the feed began publishing to YouTube, so never due a
    # video
    def not_publishable?
      released = feeder_episode.published_at
      video.nil? && released.present? && (config.publish_after.nil? || released <= config.publish_after)
    end

    # Made private on YouTube itself, which feeder leaves alone
    def private_on_youtube?
      published? && privacy_status == "private" && config.privacy_status != "private"
    end

    def metadata
      @metadata ||= Youtube::Metadata.new(feeder_episode, feed)
    end

    # The preview image uploaded for the episode, once it is processed.
    # With none, YouTube picks a frame of the video.
    def thumbnail
      feeder_episode.ready_preview_image
    end

    def thumbnail_digest
      thumbnail&.digest
    end

    # An image the video was not given yet, and that YouTube did not refuse
    def thumbnail_changed?
      digest = thumbnail_digest
      digest.present? && digest != video.thumbnail_digest
    end

    # Details that YouTube would refuse stay as they are on YouTube
    def details_changed?
      metadata.digest != video.metadata_digest && metadata.problems.empty?
    end

    # A stopped upload can go again. Only for what feeder checks itself,
    # before YouTube is sent anything.
    def fixed?
      case video&.failure_reason
      when "invalidMetadata" then metadata.problems.empty?
      when "tooLong" then !!binding.credential&.long_uploads?
      else false
      end
    end

    # Why a change to the episode's details wasn't sent to YouTube
    def details_problem
      return unless url && !outdated?

      metadata.problem_message if metadata.digest != video.metadata_digest && metadata.problems.any?
    end

    # Whether a plain text description written for the episode would get
    # its details through
    def description_refused?
      (details_problem.present? || video&.failure_reason == "invalidMetadata") && metadata.description_problem?
    end

    # Why YouTube would not take the episode's thumbnail, until it changes
    def thumbnail_error
      video.thumbnail_error.presence if video && video.thumbnail_digest == thumbnail_digest
    end

    # A new upload can be asked for: of a new file, or of one that failed
    def replaceable?
      (failed? || missing? || (outdated? && !rejected?)) && source.present? && feed.publish_youtube? && feeder_episode.feeds.include?(feed)
    end

    # On its way to YouTube, so worth asking about again soon
    def in_progress?
      return false unless connected?

      video ? (pending? || uploading? || processing?) : candidate?
    end

    # A new file is uploaded when the feed says to, or when the old one
    # never made it onto YouTube
    def replace_outdated?
      outdated? && source.present? && scheduled? && (config.on_media_change_replace? || failed? || rejected?)
    end

    # What is still to be done for the episode's video. The publishing
    # pipeline comes back while there is any, so it only lists what another
    # run could get done.
    def work
      [upload_work, (:processing if processing?), *sync_work, retire_work, retry_work].compact
    end

    def unfinished?
      work.any?
    end

    def upload_work
      if video.nil?
        :upload if candidate?
      elsif video.video_id.blank?
        # one that failed is dropped for a new file, or goes again once fixed
        :upload if video.failure_reason.blank? || !source_current? || fixed?
      elsif replace_outdated?
        :upload
      end
    end

    # Calls that bring a processed video in line with its episode
    def sync_work
      return [] unless ready? || published? || archived?

      if live?
        work = []
        work << :thumbnail if thumbnail_changed?
        work << :go_live unless published?
        work << :details if published? && details_changed?
        work << :playlist if binding.playlist_id.present? && video.playlist_item_id.blank?
        work
      elsif archived?
        []
      elsif privacy_status == "private"
        # nothing to hide, and a video uploaded ahead waits for its release
        if ready? && scheduled?
          thumbnail_changed? ? [:thumbnail] : []
        else
          [:archive]
        end
      elsif config.on_unpublish_make_private?
        [:archive]
      else
        []
      end
    end

    # A replaced video stays up until the one that replaced it is live, or
    # its episode leaves the feed
    def retire_work
      :retire if replaced.any? && (published? || (!live? && config.on_unpublish_make_private?))
    end

    # A call that failed, waiting to be made again
    def retry_work
      :retry if [video, *replaced].compact.any? { |upload| upload.retry_after.present? }
    end

    def uploaded?
      video&.video_id.present?
    end

    # Processed by YouTube, with nothing left for feeder to do
    def delivered?
      uploaded? && !error_state? && work.empty?
    end

    # Bring the delivery status in line with where the video stands
    def sync_delivery_status!
      flags = {uploaded: uploaded?, delivered: delivered?}
      current = delivery_status

      if current.nil?
        update_delivery_status(flags.merge(source_attributes)) if video || candidate?
      elsif flags.any? { |name, value| current[name] != value }
        update_delivery_status(flags)
      end
    end

    # A new upload starts, of the episode's current file
    def mark_for_upload!
      attrs = {uploaded: false, delivered: false, asset_processing_attempts: 0}.merge(source_attributes)
      current = delivery_status
      update_delivery_status(attrs) unless current && attrs.all? { |name, value| current[name] == value }
    end

    # YouTube has the whole file, and goes on to process it
    def mark_as_uploaded!(resource)
      log!(resource["id"], resource)
      update_delivery_status(uploaded: true, delivered: false, asset_processing_attempts: 0)
    end

    # Take in YouTube's copy of the video. It returns none for one that is
    # gone.
    def record_remote(resource)
      was = status
      upload = resource&.dig("status", "uploadStatus")

      if upload.nil? || upload == "deleted"
        log!(video.video_id, {"id" => video.video_id, NOT_FOUND => true})
        stop_waiting!
      else
        log!(video.video_id, resource)

        case upload
        when "processed" then clear_asset_wait!
        when "failed", "rejected" then stop_waiting!
        else increment_asset_wait!
        end
      end

      log_error_state if error_state? && status != was
    end

    def increment_asset_wait!
      update_delivery_status(asset_processing_attempts: delivery_status(true).asset_processing_attempts.to_i + 1)
    end

    def clear_asset_wait!
      update_delivery_status(asset_processing_attempts: nil) if delivery_status&.processing?
    end

    # Give up on an upload that never reached YouTube
    def drop_upload!
      video.destroy!
      Youtube::EpisodeDeliveryStatus.delete_status(feeder_episode, channel_id: channel_id) if sync_log.nil?
      reload
    end

    private

    def load(name)
      return @loaded[name] if @loaded.key?(name)

      @loaded[name] = @preloaded.key?(name) ? @preloaded[name] : yield
    end

    def log!(video_id, response)
      @loaded[:sync_log] = Youtube::SyncLog.log!(
        feeder_type: :episodes,
        feeder_id: feeder_episode.id,
        external_show_id: channel_id,
        external_id: video_id,
        api_response: response
      )
    end

    # Nothing comes back for these, so they are logged when they are found
    def log_error_state
      Rails.logger.error(
        "YouTube video #{status}",
        feed_id: feed&.id,
        episode_id: feeder_episode.id,
        youtube_channel_id: channel_id,
        youtube_video_id: video.video_id,
        reason: failure_reason || rejection_reason
      )
    end

    # YouTube won't be processing it any further, so nothing waits on it
    def stop_waiting!
      clear_asset_wait!
      video.update!(retry_after: nil) if video.retry_after.present?
    end

    def source_attributes
      current = source
      {source_url: current&.url, source_filename: current&.file_name, source_size: current&.file_size}
    end
  end
end
