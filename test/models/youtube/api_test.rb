require "test_helper"

describe Youtube::Api do
  let(:api) { Youtube::Api.new(access_token: "access-1") }
  let(:channels_url) { "https://youtube.googleapis.com/youtube/v3/channels" }

  describe "#my_channels" do
    it "lists the channels of the token" do
      body = {
        items: [{
          id: "UC123",
          snippet: {title: "My Channel"},
          status: {longUploadsStatus: "allowed"}
        }]
      }
      req = stub_request(:get, channels_url)
        .with(query: {mine: "true", part: "snippet,status"}, headers: {"Authorization" => "Bearer access-1"})
        .to_return(status: 200, body: body.to_json, headers: {"Content-Type" => "application/json"})

      channels = api.my_channels

      assert_requested req
      assert_equal 1, channels.size
      assert_equal "UC123", channels.first.id
      assert_equal "My Channel", channels.first.title
      assert_equal "allowed", channels.first.long_uploads_status
    end

    it "returns nothing for an account without a channel" do
      stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: []}.to_json, headers: {"Content-Type" => "application/json"})

      assert_empty api.my_channels
    end

    it "raises api errors with youtube's reason" do
      body = {error: {code: 403, message: "Quota exceeded", errors: [{domain: "youtube.quota", reason: "quotaExceeded", message: "Quota exceeded"}]}}
      stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
        .to_return(status: 403, body: body.to_json, headers: {"Content-Type" => "application/json"})

      err = assert_raises(Youtube::ApiError) { api.my_channels }

      assert_equal 403, err.status
      assert_equal "quotaExceeded", err.reason
      assert err.quota?
      refute err.unauthorized?
    end

    it "raises api errors for rejected tokens" do
      stub_request(:get, channels_url).with(query: hash_including(mine: "true")).to_return(status: 401, body: "")

      err = assert_raises(Youtube::ApiError) { api.my_channels }

      assert err.unauthorized?
      assert_nil err.reason
    end
  end
end
