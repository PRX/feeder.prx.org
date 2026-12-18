require "test_helper"

describe Youtube::ThumbnailPolicy do
  let(:podcast) { build_stubbed(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:episode) { build_stubbed(:episode, podcast: podcast) }
  let(:thumbnail) { Youtube::Thumbnail.new(episode: episode) }

  def token(scopes, account_id = 123)
    StubToken.new(account_id, scopes)
  end

  it "defers to the episode's policy" do
    refute Youtube::ThumbnailPolicy.new(token("feeder:read-private"), thumbnail).create?
    assert Youtube::ThumbnailPolicy.new(token("feeder:episode"), thumbnail).create?
    assert Youtube::ThumbnailPolicy.new(token("feeder:episode"), thumbnail).update?
    assert Youtube::ThumbnailPolicy.new(token("feeder:episode"), thumbnail).destroy?
    refute Youtube::ThumbnailPolicy.new(token("feeder:episode", 456), thumbnail).update?
  end

  it "has nothing to change without an episode" do
    refute Youtube::ThumbnailPolicy.new(token("feeder:episode"), Youtube::Thumbnail.new).update?
  end
end
