# frozen_string_literal: true

module Youtube
  # Uploads one video to YouTube, a few minutes at a time. Whatever stops an
  # upload is recorded on the video, so the queue is never asked to retry.
  class UploadVideoJob < ApplicationJob
    queue_as :feeder_default

    # A long upload gives its worker back between runs
    TIME_BOX = 5.minutes
    # Channels that aren't verified can't upload anything longer
    MAX_UNVERIFIED_DURATION = 15.minutes
    # A channel that reached its own daily limit isn't tried again for a while
    CHANNEL_LIMIT_WAIT = 6.hours
    SESSION_EXPIRED_WAIT = 1.minute
    # What stops an upload and is recorded on its video
    RECORDED = [
      Youtube::ResumableUpload::SessionExpired,
      Youtube::ApiError,
      Youtube::Credential::RevokedError,
      Youtube::Oauth::Error,
      Faraday::Error,
      Aws::S3::Errors::ServiceError,
      Seahorse::Client::NetworkingError
    ].freeze

    def self.max_uploads
      ENV.fetch("YOUTUBE_MAX_UPLOADS", 2).to_i
    end

    def perform(video)
      return unless ready?(video) && video.claim(job_id)

      unfinished =
        begin
          upload(video)
        ensure
          video.release
        end

      self.class.perform_later(video) if unfinished
    rescue Youtube::Video::LostOwnershipError => e
      # Another job has the upload; stop without writing state
      Rails.logger.warn("Aborting Youtube::UploadVideoJob, lost ownership of the video", {youtube_video_id: video.id, error: e.message})
    end

    private

    def ready?(video)
      return false unless video.uploadable? && !video.waiting?
      return false unless video.credential && video.feed&.publish_youtube?
      return false if wait_for_quota?(video)

      Youtube::Video.owned.count < self.class.max_uploads
    end

    # Only a new upload uses quota, not the rest of one already started
    def wait_for_quota?(video)
      resets = Youtube::Quota.exhausted_until(:uploads)
      return false if resets.nil? || video.upload_session_uri.present?

      video.update!(retry_after: resets)
      true
    end

    # True when part of the file is still to be sent
    def upload(video)
      return false unless prepare(video)

      heartbeat = -> { video.heartbeat! }
      !Youtube::ResumableUpload.new(video, s3_client: s3_client, heartbeat: heartbeat).run(deadline: TIME_BOX.from_now)
    rescue *RECORDED => error
      # Raises if the video is no longer this job's, so nothing is recorded
      video.heartbeat!
      record_error(video, error)
      false
    end

    def record_error(video, error)
      case error
      when Youtube::ResumableUpload::SessionExpired
        video.update!(upload_session_uri: nil, bytes_uploaded: 0)
        video.retry_later!(I18n.t("youtube.videos.errors.session_expired"), wait: SESSION_EXPIRED_WAIT)
      when Youtube::ApiError
        record_api_error(video, error)
      when Youtube::Credential::RevokedError
        video.update!(last_error: I18n.t("youtube.videos.errors.revoked"))
      when Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
        video.fail!("sourceMissing", I18n.t("youtube.videos.errors.source_missing"))
      else
        video.retry_later!(error.message)
      end
    end

    # Checks made before YouTube is sent anything. False when the video
    # can't be uploaded as it is.
    def prepare(video)
      if video.source.nil? || (video.upload_session_uri.blank? && !scheduled?(video))
        # The episode's file was replaced or removed, or the episode was
        # unpublished or taken out of the feed, so this one is abandoned
        video.youtube_episode.drop_upload!
        false
      elsif video.upload_session_uri.present?
        true
      elsif (metadata = Youtube::Metadata.new(video.episode, video.feed)).problems.any?
        video.fail!("invalidMetadata", metadata.problem_message)
        false
      elsif too_long?(video)
        video.fail!("tooLong", I18n.t("youtube.videos.errors.too_long"))
        false
      else
        true
      end
    end

    def scheduled?(video)
      video.youtube_episode.scheduled?
    end

    # The channel may have been verified since it was connected
    def too_long?(video)
      credential = video.credential
      return false unless video.source.duration.to_f > MAX_UNVERIFIED_DURATION

      credential.refresh_channel! unless credential.long_uploads?
      !credential.long_uploads?
    end

    def record_api_error(video, error)
      message = error.description

      if error.quota?
        video.update!(last_error: message, retry_after: Youtube::Quota.exhaust!(:uploads))
      elsif error.reason == "uploadLimitExceeded"
        video.retry_later!(message, wait: CHANNEL_LIMIT_WAIT)
      elsif error.unauthorized?
        video.credential.expire_access_token!
        video.retry_later!(message)
      elsif error.retryable?
        video.retry_later!(message)
      else
        video.fail!(error.reason || "http#{error.status}", message)
      end
    end
  end
end
