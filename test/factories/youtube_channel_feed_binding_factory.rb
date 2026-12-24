FactoryBot.define do
  factory :youtube_channel_feed_binding, class: Youtube::ChannelFeedBinding do
    feed { association(:public_feed, podcast: association(:podcast)) }
    credential { association(:youtube_credential, account_id: feed.podcast.account_id) }
  end
end
