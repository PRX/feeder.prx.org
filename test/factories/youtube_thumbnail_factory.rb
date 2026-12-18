FactoryBot.define do
  factory :youtube_thumbnail, class: Youtube::Thumbnail do
    episode
    original_url { "test/fixtures/image.png" }
    width { 1280 }
    height { 720 }
    size { 14467 }
    format { "png" }
    status { "complete" }
  end
end
