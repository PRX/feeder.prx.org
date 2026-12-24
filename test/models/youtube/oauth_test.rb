require "test_helper"

describe Youtube::Oauth do
  let(:redirect_uri) { "https://feeder.prx.org/auth/youtube/callback" }
  let(:token_json) do
    {access_token: "access-1", refresh_token: "refresh-1", expires_in: 3599, scope: Youtube::Oauth::SCOPE, token_type: "Bearer"}.to_json
  end

  describe ".authorization_url" do
    it "asks for offline access to manage the channel" do
      url = Youtube::Oauth.authorization_url(state: "some-state", redirect_uri: redirect_uri)
      query = Rack::Utils.parse_query(URI.parse(url).query)

      assert url.start_with?("https://accounts.google.com/o/oauth2/v2/auth?")
      assert_equal "youtube-client-id", query["client_id"]
      assert_equal redirect_uri, query["redirect_uri"]
      assert_equal "code", query["response_type"]
      assert_equal "https://www.googleapis.com/auth/youtube", query["scope"]
      assert_equal "offline", query["access_type"]
      assert_equal "consent", query["prompt"]
      assert_equal "some-state", query["state"]
    end
  end

  describe ".exchange_code" do
    it "trades a code for tokens" do
      req = stub_request(:post, Youtube::Oauth::TOKEN_URL)
        .with(body: {
          grant_type: "authorization_code",
          code: "the-code",
          redirect_uri: redirect_uri,
          client_id: "youtube-client-id",
          client_secret: "youtube-client-secret"
        })
        .to_return(status: 200, body: token_json)

      tokens = Youtube::Oauth.exchange_code("the-code", redirect_uri: redirect_uri)

      assert_requested req
      assert_equal "access-1", tokens.access_token
      assert_equal "refresh-1", tokens.refresh_token
      assert_in_delta 3599.seconds.from_now, tokens.expires_at, 5.seconds
      assert tokens.scope?(Youtube::Oauth::SCOPE)
      refute tokens.scope?("https://www.googleapis.com/auth/youtube.upload")
    end

    it "raises google errors" do
      stub_request(:post, Youtube::Oauth::TOKEN_URL)
        .to_return(status: 400, body: {error: "invalid_grant", error_description: "Bad Request"}.to_json)

      err = assert_raises(Youtube::Oauth::Error) { Youtube::Oauth.exchange_code("used-code", redirect_uri: redirect_uri) }

      assert err.invalid_grant?
      assert_equal "invalid_grant: Bad Request", err.message
    end

    it "raises when google cannot be reached" do
      stub_request(:post, Youtube::Oauth::TOKEN_URL).to_timeout

      err = assert_raises(Youtube::Oauth::Error) { Youtube::Oauth.exchange_code("the-code", redirect_uri: redirect_uri) }

      assert_equal "connection_failed", err.code
      refute err.invalid_grant?
    end

    it "raises on unreadable responses" do
      stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 502, body: "<html>Bad Gateway</html>")

      err = assert_raises(Youtube::Oauth::Error) { Youtube::Oauth.exchange_code("the-code", redirect_uri: redirect_uri) }

      assert_equal "http_502", err.code
    end
  end

  describe ".refresh" do
    it "gets a new access token" do
      req = stub_request(:post, Youtube::Oauth::TOKEN_URL)
        .with(body: hash_including(grant_type: "refresh_token", refresh_token: "refresh-1"))
        .to_return(status: 200, body: {access_token: "access-2", expires_in: 3599, scope: Youtube::Oauth::SCOPE}.to_json)

      tokens = Youtube::Oauth.refresh("refresh-1")

      assert_requested req
      assert_equal "access-2", tokens.access_token
      assert_nil tokens.refresh_token
    end
  end

  describe ".revoke" do
    it "revokes a token" do
      req = stub_request(:post, Youtube::Oauth::REVOKE_URL).with(body: {token: "refresh-1"}).to_return(status: 200, body: "{}")

      assert Youtube::Oauth.revoke("refresh-1")
      assert_requested req
    end

    it "accepts a token google no longer knows" do
      stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 400, body: {error: "invalid_token"}.to_json)

      assert Youtube::Oauth.revoke("refresh-1")
    end

    it "raises when the token may still be valid" do
      stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 503, body: "")

      assert_raises(Youtube::Oauth::Error) { Youtube::Oauth.revoke("refresh-1") }
    end
  end
end
