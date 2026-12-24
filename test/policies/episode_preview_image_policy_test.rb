require "test_helper"

describe EpisodePreviewImagePolicy do
  let(:podcast) { build_stubbed(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:episode) { build_stubbed(:episode, podcast: podcast) }
  let(:image) { EpisodePreviewImage.new(episode: episode) }

  def token(scopes, account_id = 123)
    StubToken.new(account_id, scopes)
  end

  it "defers to the episode's policy" do
    refute EpisodePreviewImagePolicy.new(token("feeder:read-private"), image).create?
    assert EpisodePreviewImagePolicy.new(token("feeder:episode"), image).create?
    assert EpisodePreviewImagePolicy.new(token("feeder:episode"), image).update?
    assert EpisodePreviewImagePolicy.new(token("feeder:episode"), image).destroy?
    refute EpisodePreviewImagePolicy.new(token("feeder:episode", 456), image).update?
  end

  it "has nothing to change without an episode" do
    refute EpisodePreviewImagePolicy.new(token("feeder:episode"), EpisodePreviewImage.new).update?
  end
end
