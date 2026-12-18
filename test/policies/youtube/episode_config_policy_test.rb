require "test_helper"

describe Youtube::EpisodeConfigPolicy do
  let(:account_id) { 123 }
  let(:podcast) { build_stubbed(:podcast, prx_account_uri: "/api/v1/accounts/#{account_id}") }
  let(:episode) { build_stubbed(:episode, podcast: podcast) }
  let(:config) { Youtube::EpisodeConfig.new(episode: episode) }

  def token(scopes, set_account_id = account_id)
    StubToken.new(set_account_id, scopes)
  end

  it "follows the episode's policy" do
    assert Youtube::EpisodeConfigPolicy.new(token("feeder:read-private"), config).show?
    refute Youtube::EpisodeConfigPolicy.new(token("feeder:read-private"), config).create_or_update?
    assert Youtube::EpisodeConfigPolicy.new(token("feeder:episode"), config).create_or_update?
    refute Youtube::EpisodeConfigPolicy.new(token("feeder:episode", account_id + 1), config).create_or_update?
  end
end
