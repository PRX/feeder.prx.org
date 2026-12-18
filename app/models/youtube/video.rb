# frozen_string_literal: true

module Youtube
  # One upload of an episode's video to a channel: what the upload needs to
  # carry on, and what feeder has done with the video since. How far it has
  # got is on the episode's delivery status, and what YouTube says of it on
  # the sync log (see Youtube::Episode). A replaced video keeps its row,
  # superseded by the one that replaced it.
  class Video < ApplicationRecord
    # How long a worker holds a video without reporting progress
    LEASE = 10.minutes
    MAX_RETRY_WAIT = 6.hours

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_videos
    belongs_to :feed, -> { with_deleted }, class_name: "::Feed", optional: true
    belongs_to :credential, class_name: "Youtube::Credential", optional: true, inverse_of: :videos

    encrypts :upload_session_uri

    validates :channel_id, presence: true

    scope :current, -> { where(superseded_at: nil) }
    scope :replaced, -> { where.not(superseded_at: nil) }
    # Replaced videos that may still be up on YouTube
    scope :showing, -> { replaced.where(archived_at: nil).where.not(video_id: nil) }
    scope :leased, -> { where("youtube_videos.locked_until > ?", Time.current) }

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

    def leased?
      locked_until.present? && locked_until.future?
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

    # One worker uploads a video at a time. A second delivery of the same
    # job finds the lease taken.
    def claim_lease
      token = SecureRandom.hex(16)
      claimed = self.class.where(id: id)
        .where("locked_until IS NULL OR locked_until < ?", Time.current)
        .update_all(lock_token: token, locked_until: LEASE.from_now)
      reload if claimed == 1
      claimed == 1 && lock_token == token
    end

    # Save how far the upload is and keep the lease. False once another
    # worker holds it.
    def record_progress(bytes)
      held = self.class.where(id: id, lock_token: lock_token)
        .update_all(bytes_uploaded: bytes, locked_until: LEASE.from_now, updated_at: Time.current)
      self.bytes_uploaded = bytes if held == 1
      clear_attribute_changes(%i[bytes_uploaded])
      held == 1
    end

    def release_lease
      return if lock_token.blank? || destroyed?

      self.class.where(id: id, lock_token: lock_token).update_all(lock_token: nil, locked_until: nil)
      assign_attributes(lock_token: nil, locked_until: nil)
      clear_attribute_changes(%i[lock_token locked_until])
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
  end
end
