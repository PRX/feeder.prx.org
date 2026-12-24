FactoryBot.define do
  factory :youtube_video, class: Youtube::Video do
    episode { association(:hls_video_episode) }
    feed { episode.podcast.default_feed }
    credential { association(:youtube_credential, account_id: episode.podcast.account_id) }
    channel_id { credential.channel_id }
    source_segmentation { episode.uncut&.segmentation }

    # Where a video stands is kept on its episode's delivery status and sync
    # log, which are written to match. A replaced video has neither.
    transient do
      status { video_id.present? ? :ready : :pending }
      privacy_status { nil }
      rejection_reason { nil }
      api_response { nil }
      checked_at { nil }
      source_url { episode.uncut&.url }
      source_size { episode.uncut&.file_size }
    end

    after(:build) do |video, evaluator|
      status = evaluator.status.to_sym

      video.upload_session_uri ||= "https://upload.example/session" if status == :uploading
      if %i[processing ready published archived rejected missing].include?(status)
        video.video_id ||= "vid#{SecureRandom.hex(4)}"
        video.uploaded_at ||= Time.current
      end
      video.published_at ||= Time.current if status == :published
      video.archived_at ||= Time.current if status == :archived
      video.failure_reason ||= "failed" if status == :failed && video.video_id.blank?
    end

    after(:create) do |video, evaluator|
      next if video.superseded_at.present?

      status = evaluator.status.to_sym
      uploaded = video.video_id.present?

      Youtube::EpisodeDeliveryStatus.update_status(
        video.episode,
        {
          uploaded: uploaded,
          delivered: status == :published,
          asset_processing_attempts: (0 if !uploaded || status == :processing),
          source_url: evaluator.source_url,
          source_size: evaluator.source_size,
          source_filename: video.episode.uncut&.file_name
        },
        channel_id: video.channel_id
      )
      next unless uploaded

      resource =
        if status == :missing
          {"id" => video.video_id, Youtube::Episode::NOT_FOUND => true}
        else
          upload = {processing: "uploaded", failed: "failed", rejected: "rejected"}.fetch(status, "processed")
          privacy = evaluator.privacy_status || {published: "public", ready: "private", archived: "private"}[status]
          remote = {
            "uploadStatus" => upload,
            "privacyStatus" => privacy,
            "failureReason" => (video.failure_reason if status == :failed),
            "rejectionReason" => evaluator.rejection_reason
          }.compact
          given = evaluator.api_response&.deep_stringify_keys || {}
          {"id" => video.video_id}.merge(given).merge("status" => remote.merge(given["status"] || {}))
        end
      # YouTube's reason is on the log, and only feeder's own is on the video
      video.update_column(:failure_reason, nil) if status == :failed

      log = Youtube::SyncLog.log!(
        feeder_type: :episodes,
        feeder_id: video.episode_id,
        external_show_id: video.channel_id,
        external_id: video.video_id,
        api_response: resource
      )
      log.update_column(:updated_at, evaluator.checked_at) if evaluator.checked_at
    end
  end
end
