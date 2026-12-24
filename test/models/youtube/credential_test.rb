require "test_helper"

describe Youtube::Credential do
  let(:redirect_uri) { "https://feeder.prx.org/auth/youtube/callback" }
  let(:channels_url) { "https://youtube.googleapis.com/youtube/v3/channels" }
  let(:json) { {"Content-Type" => "application/json"} }

  def stub_token(body = {}, status: 200)
    defaults = {access_token: "access-1", refresh_token: "refresh-1", expires_in: 3599, scope: Youtube::Oauth::SCOPE}
    stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: status, body: defaults.merge(body).to_json)
  end

  def stub_channels(items = [{id: "UC123", snippet: {title: "My Channel"}, status: {longUploadsStatus: "eligible"}}])
    stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
      .to_return(status: 200, body: {items: items}.to_json, headers: json)
  end

  def stub_revoke(status: 200)
    stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: status, body: "{}")
  end

  def connect!
    Youtube::Credential.connect!(account_id: 123, code: "the-code", redirect_uri: redirect_uri, user_id: 456)
  end

  describe ".connect!" do
    it "saves the channel and its tokens" do
      stub_token
      stub_channels

      credential = connect!

      assert credential.persisted?
      assert credential.active?
      assert_equal 123, credential.account_id
      assert_equal 456, credential.connected_by_user_id
      assert_equal "UC123", credential.channel_id
      assert_equal "My Channel", credential.channel_title
      assert_equal "eligible", credential.long_uploads_status
      refute credential.long_uploads?
      assert_equal "refresh-1", credential.refresh_token
      assert_equal "access-1", credential.access_token
      assert_in_delta 3599.seconds.from_now, credential.access_token_expires_at, 5.seconds
      assert_equal Youtube::Oauth::SCOPE, credential.scopes
    end

    it "encrypts tokens" do
      stub_token
      stub_channels

      raw = Youtube::Credential.connection.select_one("SELECT refresh_token, access_token FROM youtube_credentials WHERE id = #{connect!.id}")

      refute_includes raw["refresh_token"], "refresh-1"
      refute_includes raw["access_token"], "access-1"
    end

    it "replaces the tokens of a channel connected again" do
      existing = create(:youtube_credential, account_id: 123, channel_id: "UC123", refresh_token: nil, access_token: nil, status: "revoked")
      other_account = create(:youtube_credential, account_id: 789, channel_id: "UC123")
      stub_token
      stub_channels

      assert_no_difference "Youtube::Credential.count" do
        assert_equal existing, connect!
      end

      assert existing.reload.active?
      assert_equal "refresh-1", existing.refresh_token
      assert_equal "refresh-token", other_account.reload.refresh_token
    end

    it "does not keep a grant without the youtube scope" do
      stub_token({scope: "https://www.googleapis.com/auth/youtube.readonly"})
      revoke = stub_revoke

      err = assert_raises(Youtube::Credential::ConnectError) { connect! }

      assert_equal :missing_scope, err.reason
      assert_requested revoke
      assert_equal 0, Youtube::Credential.count
    end

    it "does not keep a grant for an account without a channel" do
      stub_token
      stub_channels([])
      revoke = stub_revoke

      err = assert_raises(Youtube::Credential::ConnectError) { connect! }

      assert_equal :no_channel, err.reason
      assert_requested revoke
      assert_equal 0, Youtube::Credential.count
    end

    it "does not keep a grant when the channel lookup fails" do
      stub_token
      stub_request(:get, channels_url).with(query: hash_including(mine: "true")).to_return(status: 500, body: "")
      revoke = stub_revoke(status: 503)

      err = assert_raises(Youtube::Credential::ConnectError) { connect! }

      assert_equal :channel_lookup_failed, err.reason
      assert_requested revoke
    end

    it "fails when the code cannot be exchanged" do
      stub_token({error: "invalid_grant", access_token: nil}, status: 400)

      err = assert_raises(Youtube::Credential::ConnectError) { connect! }

      assert_equal :exchange_failed, err.reason
    end
  end

  describe "#fresh_access_token" do
    it "returns a token with time left" do
      credential = create(:youtube_credential, access_token_expires_at: 10.minutes.from_now)

      assert_equal "access-token", credential.fresh_access_token
      assert_not_requested :post, Youtube::Oauth::TOKEN_URL
    end

    it "refreshes a token that is about to expire" do
      credential = create(:youtube_credential, access_token_expires_at: 2.minutes.from_now)
      req = stub_request(:post, Youtube::Oauth::TOKEN_URL)
        .with(body: hash_including(grant_type: "refresh_token", refresh_token: "refresh-token"))
        .to_return(status: 200, body: {access_token: "access-2", expires_in: 3599}.to_json)

      assert_equal "access-2", credential.fresh_access_token

      assert_requested req
      credential.reload
      assert_equal "access-2", credential.access_token
      assert_equal "refresh-token", credential.refresh_token
      assert_equal Youtube::Oauth::SCOPE, credential.scopes
      assert_in_delta 3599.seconds.from_now, credential.access_token_expires_at, 5.seconds
    end

    it "marks the credential revoked when google refuses the refresh token" do
      credential = create(:youtube_credential, access_token_expires_at: 1.minute.ago)
      stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 400, body: {error: "invalid_grant"}.to_json)

      assert_raises(Youtube::Credential::RevokedError) { credential.fresh_access_token }

      credential.reload
      assert credential.revoked?
      assert_nil credential.refresh_token
      assert_nil credential.access_token
    end

    it "stays active when google has a temporary problem" do
      credential = create(:youtube_credential, access_token_expires_at: 1.minute.ago)
      stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 503, body: "")

      assert_raises(Youtube::Oauth::Error) { credential.fresh_access_token }

      assert credential.reload.active?
      assert_equal "refresh-token", credential.refresh_token
    end

    it "does not ask google about a revoked credential" do
      credential = create(:youtube_credential, status: "revoked", refresh_token: nil, access_token: nil)

      assert_raises(Youtube::Credential::RevokedError) { credential.fresh_access_token }
      assert_not_requested :post, Youtube::Oauth::TOKEN_URL
    end
  end

  describe "#destroy" do
    it "revokes the grant with google" do
      credential = create(:youtube_credential)
      revoke = stub_request(:post, Youtube::Oauth::REVOKE_URL).with(body: {token: "refresh-token"}).to_return(status: 200, body: "{}")

      assert credential.destroy
      assert_requested revoke
    end

    it "keeps the credential when it cannot be revoked" do
      credential = create(:youtube_credential)
      stub_revoke(status: 503)

      refute credential.destroy

      assert credential.persisted?
      assert_equal ["Unable to revoke access with Google. Please try again."], credential.errors.full_messages
    end

    it "stays while a feed publishes to its channel" do
      revoke = stub_revoke
      podcast = create(:podcast, prx_account_uri: "/api/v1/accounts/123")
      credential = create(:youtube_credential, account_id: 123)
      binding = create(:youtube_channel_feed_binding, feed: podcast.default_feed, credential: credential)

      refute credential.destroy
      assert_includes credential.errors.details[:base], {error: :in_use}
      assert_equal [podcast.default_feed], credential.connected_feeds.to_a
      assert_not_requested revoke

      binding.destroy
      assert credential.reload.destroy
      assert_requested revoke
    end

    it "removes a credential that has no tokens left" do
      credential = create(:youtube_credential, status: "revoked", refresh_token: nil, access_token: nil)

      assert credential.destroy
      assert_not_requested :post, Youtube::Oauth::REVOKE_URL
    end
  end

  it "forgets what youtube returned about its videos when it is removed" do
    credential = create(:youtube_credential)
    video = create(:youtube_video, credential: credential, video_id: "vid1", status: "published")
    other = create(:youtube_video, video_id: "vid2", status: "published")
    stub_revoke

    assert credential.destroy

    assert_nil video.reload.youtube_episode.sync_log.api_response
    assert_equal "vid1", video.youtube_episode.sync_log.external_id
    assert_nil video.credential_id
    assert_equal "vid1", video.video_id
    assert other.youtube_episode.sync_log.api_response.present?
  end

  it "keeps its videos as they are when it cannot be removed" do
    credential = create(:youtube_credential)
    video = create(:youtube_video, credential: credential, video_id: "vid1", status: "published")
    stub_revoke(status: 500)

    refute credential.destroy

    assert_equal "vid1", video.reload.youtube_episode.sync_log.api_response["id"]
    assert_equal credential.id, video.credential_id
  end

  describe "#refresh_channel!" do
    it "reads the channel's upload limits again" do
      credential = create(:youtube_credential, channel_id: "UC123", long_uploads_status: "eligible")
      stub_channels([{id: "UC123", snippet: {title: "Renamed"}, status: {longUploadsStatus: "allowed"}}])

      credential.refresh_channel!

      assert credential.reload.long_uploads?
      assert_equal "Renamed", credential.channel_title
    end

    it "keeps what it knows when the channel is not returned" do
      credential = create(:youtube_credential, channel_id: "UC123", long_uploads_status: "eligible")
      stub_channels([])

      credential.refresh_channel!

      assert_equal "eligible", credential.reload.long_uploads_status
    end
  end

  it "refreshes a token that was turned down" do
    credential = create(:youtube_credential)
    stub_token({access_token: "access-2"})

    credential.expire_access_token!

    assert_equal "access-2", credential.fresh_access_token
  end

  it "is unique to an account and channel" do
    create(:youtube_credential, account_id: 123, channel_id: "UC123")

    assert build(:youtube_credential, account_id: 456, channel_id: "UC123").valid?
    refute build(:youtube_credential, account_id: 123, channel_id: "UC123").valid?
  end
end
