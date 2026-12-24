require "test_helper"

class YoutubeOauthCallbacksControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:channels_url) { "https://youtube.googleapis.com/youtube/v3/channels" }

  setup_current_user { build(:user, account_id: 123) }

  # start the flow, returning the state google will send back
  def start_oauth
    post podcast_youtube_credentials_url(podcast)
    Rack::Utils.parse_query(URI.parse(response.location).query)["state"]
  end

  def stub_google(channels: [{id: "UC123", snippet: {title: "My Channel"}, status: {longUploadsStatus: "allowed"}}])
    token = {access_token: "access-1", refresh_token: "refresh-1", expires_in: 3599, scope: Youtube::Oauth::SCOPE}
    stub_request(:post, Youtube::Oauth::TOKEN_URL)
      .with(body: hash_including(code: "the-code", redirect_uri: youtube_oauth_callback_url))
      .to_return(status: 200, body: token.to_json)
    stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
      .to_return(status: 200, body: {items: channels}.to_json, headers: {"Content-Type" => "application/json"})
  end

  # everything logged while the block runs, at any level
  def logged
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  test "keeps google's code, the state and the tokens out of the log" do
    state = start_oauth
    stub_google

    log = logged { get youtube_oauth_callback_url(code: "the-code", state: state) }

    assert_includes log, "YoutubeOauthCallbacksController"
    assert_includes log, "youtube_credentials"
    ["the-code", state, "access-1", "refresh-1"].each do |secret|
      refute_includes log, secret
    end
  end

  test "connects the channel google authorized" do
    state = start_oauth
    stub_google

    assert_difference "Youtube::Credential.count", 1 do
      get youtube_oauth_callback_url(code: "the-code", state: state)
    end

    credential = Youtube::Credential.last
    assert_equal 123, credential.account_id
    assert_equal 123, credential.connected_by_user_id
    assert_equal "UC123", credential.channel_id
    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "Connected YouTube channel My Channel", flash[:notice]
  end

  test "ignores a reloaded callback" do
    state = start_oauth
    stub_google
    get youtube_oauth_callback_url(code: "the-code", state: state)
    WebMock.reset!

    assert_no_difference "Youtube::Credential.count" do
      get youtube_oauth_callback_url(code: "the-code", state: state)
    end

    assert_redirected_to podcast_integrations_url(podcast)
    assert_nil flash[:alert]
  end

  test "rejects a callback with the wrong state" do
    start_oauth

    assert_no_difference "Youtube::Credential.count" do
      get youtube_oauth_callback_url(code: "the-code", state: "not-the-state")
    end

    assert_redirected_to root_url
    assert_equal "That YouTube connection request is no longer valid. Please try connecting again.", flash[:alert]
    assert_not_requested :post, Youtube::Oauth::TOKEN_URL
  end

  test "rejects a callback that was never started" do
    get youtube_oauth_callback_url(code: "the-code", state: "")

    assert_redirected_to root_url
    assert_not_requested :post, Youtube::Oauth::TOKEN_URL
  end

  test "explains when access was not granted" do
    state = start_oauth

    assert_no_difference "Youtube::Credential.count" do
      get youtube_oauth_callback_url(error: "access_denied", state: state)
    end

    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "The YouTube channel was not connected, because access was not granted.", flash[:alert]
    assert_not_requested :post, Youtube::Oauth::TOKEN_URL
  end

  test "explains when the google account has no channel" do
    state = start_oauth
    stub_google(channels: [])
    revoke = stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 200, body: "{}")

    assert_no_difference "Youtube::Credential.count" do
      get youtube_oauth_callback_url(code: "the-code", state: state)
    end

    assert_requested revoke
    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "That Google account does not have a YouTube channel.", flash[:alert]
  end

  test "checks permissions before talking to google" do
    state = start_oauth

    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      get youtube_oauth_callback_url(code: "the-code", state: state)

      assert_response :forbidden
    end

    assert_not_requested :post, Youtube::Oauth::TOKEN_URL
    assert_equal 0, Youtube::Credential.count
  end

  test "does not connect podcasts outside the pilot" do
    state = start_oauth

    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production")) do
      get youtube_oauth_callback_url(code: "the-code", state: state)

      assert_response :forbidden
    end

    assert_not_requested :post, Youtube::Oauth::TOKEN_URL
  end
end
