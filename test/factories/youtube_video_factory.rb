FactoryBot.define do
  factory :youtube_video, class: Youtube::Video do
    episode { association(:hls_video_episode) }
    feed { episode.podcast.default_feed }
    credential { association(:youtube_credential, account_id: episode.podcast.account_id) }
    channel_id { credential.channel_id }
    source_media_resource_id { episode.uncut&.id }
    source_guid { episode.uncut&.guid }
    source_size { episode.uncut&.file_size }
    source_segmentation { episode.uncut&.segmentation }
  end
end
