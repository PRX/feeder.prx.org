# frozen_string_literal: true

module Youtube
  # One upload of an episode's video to a channel: what the upload needs to
  # carry on, and what feeder has done with the video since. How far it has
  # got is on the episode's delivery status, and what YouTube says of it on
  # the sync log (see Youtube::Episode). A replaced video keeps its row,
  # superseded by the one that replaced it.
  class Video < ApplicationRecord
    # How long an upload can go without a heartbeat before its job is taken
    # for dead, as for a pipeline
    HEARTBEAT_STALE_AFTER = PublishingPipelineState::HEARTBEAT_STALE_AFTER
    MAX_RETRY_WAIT = 6.hours

    # Raised when another job took the upload over; the job must stop
    # without writing any more state.
    class LostOwnershipError < StandardError; end

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_videos
    belongs_to :feed, -> { with_deleted }, class_name: "::Feed", optional: true
    belongs_to :credential, class_name: "Youtube::Credential", optional: true, inverse_of: :videos

    encrypts :upload_session_uri

    validates :channel_id, presence: true

    scope :current, -> { where(superseded_at: nil) }
    scope :replaced, -> { where.not(superseded_at: nil) }
    # Replaced videos that may still be up on YouTube
    scope :showing, -> { replaced.where(archived_at: nil).where.not(video_id: nil) }
    # Being uploaded by a job that is still alive
    scope :owned, -> { where("youtube_videos.heartbeat_at > ?", HEARTBEAT_STALE_AFTER.ago) }

    attr_writer :youtube_episode

    # A new upload of the episode's current file, for the feed's channel
    def self.create_for!(episode, feed)
      binding = feed.youtube_channel_feed_binding

      transaction do
        video = create!(
          episode: episode,
          feed: feed,
          credential: binding.credential,
          channel_id: binding.channel_id,
          source_segmentation: episode.youtube_source&.segmentation
        )
        video.youtube_episode.mark_for_upload!
        video
      end
    end

    # Where the episode's delivery status and sync log for the channel are
    # read and written
    def youtube_episode
      @youtube_episode ||= begin
        current = superseded_at.nil? ? {video: self} : {}
        Youtube::Episode.new(feeder_episode: episode, feed: feed, channel_id: channel_id, **current)
      end
    end

    def reload(*)
      @youtube_episode = nil
      super
    end

    def url
      "https://www.youtube.com/watch?v=#{video_id}" if video_id.present?
    end

    # Not on YouTube yet, and nothing has stopped it getting there
    def uploadable?
      video_id.blank? && failure_reason.blank? && superseded_at.nil?
    end

    # Waiting out a quota, an outage, or the time between retries
    def waiting?
      retry_after.present? && retry_after.future?
    end

    def owned?
      heartbeat_at.present? && heartbeat_at > HEARTBEAT_STALE_AFTER.ago
    end

    # The file it is an upload of, while that is still the episode's
    def source
      return if superseded_at.present?

      current = episode.youtube_source
      current if current && current.url == youtube_episode.delivery_status&.source_url
    end

    # How much of the file has been sent, as a percentage
    def progress
      size = youtube_episode.delivery_status&.source_size.to_i
      return 0 unless size.positive?

      (bytes_uploaded.to_f / size * 100).floor.clamp(0, 100)
    end

    # The kept ranges of the file on YouTube. Breaks can change without a
    # new upload, so the episode's own are used while its file is the same.
    def segmentation
      segments = source ? source.segmentation : source_segmentation
      Array(segments).select { |segment| segment.is_a?(Array) }
    end

    # Where the breaks fall, in seconds into the file
    def ad_breaks
      segmentation[0...-1].map(&:last).compact
    end

    # Sections marked for removal, which are still in the file. The last
    # has no end when it runs to the end of the file.
    def removed_sections
      segments = segmentation
      return [] if segments.empty?

      removed = segments.each_cons(2).reject { |before, after| before.last == after.first }.map { |before, after| [before.last, after.first] }
      removed.unshift([0, segments.first.first]) if segments.first.first.to_f.positive?
      removed.push([segments.last.last, nil]) if segments.last.last.present?
      removed
    end

    # One job uploads a video at a time. A second delivery of the job, or a
    # second job for the video, finds it owned. A dead job's video can be
    # taken once its heartbeat is stale.
    def claim(job_id)
      claimed = self.class.where(id: id)
        .where("heartbeat_at IS NULL OR heartbeat_at < ?", HEARTBEAT_STALE_AFTER.ago)
        .update_all(job_id: job_id, heartbeat_at: heartbeat_time)
      reload if claimed == 1
      claimed == 1
    end

    # Worker liveness, with anything else to save. Raises once another job
    # owns the video, so a job that lost it writes nothing.
    def heartbeat!(attributes = {})
      stamped = attributes.merge(heartbeat_at: heartbeat_time)
      held = job_id.present? ? as_owner.update_all(stamped.merge(updated_at: stamped[:heartbeat_at])) : 0
      raise LostOwnershipError, "Youtube::Video #{id} is not owned by job #{job_id.inspect}" unless held == 1

      assign_attributes(stamped)
      clear_attribute_changes(stamped.keys)
    end

    def record_progress(bytes)
      heartbeat!(bytes_uploaded: bytes)
    end

    def release
      return if job_id.blank? || destroyed?

      as_owner.update_all(job_id: nil, heartbeat_at: nil)
      assign_attributes(job_id: nil, heartbeat_at: nil)
      clear_attribute_changes(%i[job_id heartbeat_at])
    end

    # Try again later, waiting longer after each failure
    def retry_later!(message, wait: nil)
      count = error_count + 1
      wait ||= [(2**count).minutes, MAX_RETRY_WAIT].min
      update!(last_error: message, error_count: count, retry_after: wait.from_now)
    end

    # Stop the upload, for a reason that a retry won't fix
    def fail!(reason, message)
      update!(failure_reason: reason, last_error: message, retry_after: nil, upload_session_uri: nil)
    end

    private

    # The row as this job last stamped it. Matching the heartbeat too tells
    # apart two deliveries of the same job.
    def as_owner
      self.class.where(id: id, job_id: job_id, heartbeat_at: heartbeat_at)
    end

    # To the precision the column keeps, so it can be matched again
    def heartbeat_time
      Time.current.floor(6)
    end
  end
end
