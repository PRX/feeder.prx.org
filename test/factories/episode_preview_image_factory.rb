FactoryBot.define do
  factory :episode_preview_image, class: EpisodePreviewImage do
    episode
    original_url { "test/fixtures/image.png" }
    width { 1280 }
    height { 720 }
    size { 14467 }
    format { "png" }
    status { "complete" }
  end
end
