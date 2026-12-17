# frozen_string_literal: true

module Youtube
  # A video uploaded to YouTube for an episode, and what is known of it there.
  # A replaced video keeps its row, superseded by the one that replaced it.
  class Video < ApplicationRecord
    # How long a worker holds a video without reporting progress
    LEASE = 10.minutes
    MAX_RETRY_WAIT = 6.hours
    # After this many failed tries running, or this long with nothing
    # happening, the pipeline stops coming back for a video
    MAX_RETRIES = 10
    STALE_AFTER = 1.day

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_videos
    belongs_to :feed, -> { with_deleted }, class_name: "::Feed", optional: true
    belongs_to :credential, class_name: "Youtube::Credential", optional: true, inverse_of: :videos

    # failure_reason holds why a failed video failed: YouTube's own reason
    # for a failed upload, or the reason of the API error that stopped it
    enum :status, %w[pending uploading processing ready published archived failed rejected missing].to_enum_h

    encrypts :upload_session_uri

    validates :channel_id, presence: true

    scope :current, -> { where(superseded_at: nil) }
    scope :replaced, -> { where.not(superseded_at: nil) }
    scope :leased, -> { where("youtube_videos.locked_until > ?", Time.current) }

    # A pending video of the episode's current file, for the feed's channel
    def self.create_for!(episode, feed)
      binding = feed.youtube_channel_feed_binding
      source = episode.youtube_source

      create!(
        episode: episode,
        feed: feed,
        credential: binding.credential,
        channel_id: binding.channel_id,
        source_media_resource_id: source.id,
        source_guid: source.guid,
        source_size: source.file_size,
        source_segmentation: source.segmentation
      )
    end

    def url
      "https://www.youtube.com/watch?v=#{video_id}" if video_id.present?
    end

    def uploadable?
      (pending? || uploading?) && superseded_at.nil?
    end

    # Waiting out a quota, an outage, or the time between retries
    def waiting?
      retry_after.present? && retry_after.future?
    end

    def leased?
      locked_until.present? && locked_until.future?
    end

    # Still on its way to YouTube, or with a call to try again, so the
    # publishing pipeline has to come back for it
    def unfinished?
      return false if error_count >= MAX_RETRIES
      return true if uploadable?
      return retry_after > STALE_AFTER.ago if retry_after.present?

      processing? && superseded_at.nil? && (uploaded_at || updated_at) > STALE_AFTER.ago
    end

    # Take in YouTube's copy of the video. It returns none for one that is
    # gone.
    def record_remote(resource)
      remote = resource&.dig("status") || {}
      attrs = {api_response: resource, last_checked_at: Time.current, upload_status: remote["uploadStatus"]}

      case remote["uploadStatus"]
      when nil, "deleted" then attrs.merge!(status: :missing, api_response: nil, retry_after: nil)
      when "processed" then attrs[:status] = :ready if processing? || missing?
      when "failed" then attrs.merge!(status: :failed, failure_reason: remote["failureReason"], retry_after: nil)
      when "rejected" then attrs.merge!(status: :rejected, rejection_reason: remote["rejectionReason"], retry_after: nil)
      end

      update!(privacy_status: remote["privacyStatus"] || privacy_status, **attrs)
    end

    # The file it was made from, while that is still the episode's
    def source
      current = episode.youtube_source
      current if current && current.guid == source_guid
    end

    # The episode's file was replaced after this one went to YouTube
    def outdated?
      video_id.present? && source.nil?
    end

    # How much of the file has been sent, as a percentage
    def progress
      return 0 unless source_size.to_i.positive?

      (bytes_uploaded.to_f / source_size * 100).floor.clamp(0, 100)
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

    # Stop trying, for a reason that a retry won't fix
    def fail!(reason, message)
      update!(status: :failed, failure_reason: reason, last_error: message, retry_after: nil, upload_session_uri: nil)
    end
  end
end
