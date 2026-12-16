require "test_helper"

describe Youtube::FeedSettingsPolicy do
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:settings) { Youtube::FeedSettings.new(podcast.default_feed) }

  def token(scopes, account_id = 123)
    StubToken.new(account_id, scopes)
  end

  it "defers to the feed's policy" do
    assert Youtube::FeedSettingsPolicy.new(token("feeder:read-private"), settings).show?
    refute Youtube::FeedSettingsPolicy.new(token("feeder:read-private"), settings).create_or_update?
    assert Youtube::FeedSettingsPolicy.new(token("feeder:podcast-edit"), settings).create_or_update?
    refute Youtube::FeedSettingsPolicy.new(token("feeder:podcast-edit", 456), settings).create_or_update?
  end

  it "does not allow changes to a locked feed" do
    podcast.default_feed.update!(edit_locked: true)

    refute Youtube::FeedSettingsPolicy.new(token("feeder:podcast-edit"), settings).create_or_update?
  end
end
