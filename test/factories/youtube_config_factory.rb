FactoryBot.define do
  factory :youtube_config, class: Youtube::Config do
    feed { association(:public_feed, podcast: association(:podcast)) }
    privacy_status { "public" }
    on_unpublish { "make_private" }
    publish_enabled { true }
  end
end
