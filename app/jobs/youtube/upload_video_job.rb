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

    def self.max_uploads
      ENV.fetch("YOUTUBE_MAX_UPLOADS", 2).to_i
    end

    def perform(video)
      return unless ready?(video) && video.claim_lease

      unfinished =
        begin
          upload(video)
        ensure
          video.release_lease
        end

      self.class.perform_later(video) if unfinished
    end

    private

    def ready?(video)
      return false unless video.uploadable? && !video.waiting?
      return false unless video.credential && video.feed&.publish_youtube?
      return false if wait_for_quota?(video)

      Youtube::Video.leased.count < self.class.max_uploads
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

      !Youtube::ResumableUpload.new(video, s3_client: s3_client).run(deadline: TIME_BOX.from_now)
    rescue Youtube::ResumableUpload::LeaseLost
      false
    rescue Youtube::ResumableUpload::SessionExpired
      video.update!(upload_session_uri: nil, bytes_uploaded: 0)
      video.retry_later!(I18n.t("youtube.videos.errors.session_expired"), wait: SESSION_EXPIRED_WAIT)
      false
    rescue Youtube::ApiError => error
      record_api_error(video, error)
      false
    rescue Youtube::Credential::RevokedError
      video.update!(last_error: I18n.t("youtube.videos.errors.revoked"))
      false
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      video.fail!("sourceMissing", I18n.t("youtube.videos.errors.source_missing"))
      false
    rescue Youtube::Oauth::Error, Faraday::Error, Aws::S3::Errors::ServiceError, Seahorse::Client::NetworkingError => error
      video.retry_later!(error.message)
      false
    end

    # Checks made before YouTube is sent anything. False when the video
    # can't be uploaded as it is.
    def prepare(video)
      if video.source.nil? || (video.upload_session_uri.blank? && !scheduled?(video))
        # The episode's file was replaced or removed, or the episode was
        # unpublished or taken out of the feed, so this one is abandoned
        video.destroy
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
      video.feed.episodes.where.not(published_at: nil).exists?(id: video.episode_id)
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
