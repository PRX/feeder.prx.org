require "test_helper"

class YoutubeCredentialsControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }

  setup_current_user { build(:user, account_id: 123) }

  def in_production(&block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production"), &block)
  end

  test "sends the user to google to connect a channel" do
    post podcast_youtube_credentials_url(podcast)

    assert_response :redirect
    location = URI.parse(response.location)
    query = Rack::Utils.parse_query(location.query)
    assert_equal "accounts.google.com", location.host
    assert_equal youtube_oauth_callback_url, query["redirect_uri"]
    assert_equal "https://www.googleapis.com/auth/youtube", query["scope"]
    assert_equal session[:youtube_oauth]["state"], query["state"]
    assert_equal podcast.id, session[:youtube_oauth]["podcast_id"]
    assert_operator query["state"].length, :>=, 32
  end

  test "does not connect channels for a read only user" do
    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      post podcast_youtube_credentials_url(podcast)

      assert_response :forbidden
      assert_nil session[:youtube_oauth]
    end
  end

  test "does not connect channels to another account" do
    podcast.update!(prx_account_uri: "/api/v1/accounts/456")

    post podcast_youtube_credentials_url(podcast)

    assert_response :forbidden
  end

  test "does not connect channels for podcasts outside the pilot" do
    in_production do
      post podcast_youtube_credentials_url(podcast)

      assert_response :forbidden
      assert_nil session[:youtube_oauth]
    end
  end

  test "connects channels for pilot podcasts" do
    in_production do
      Youtube.stub(:pilot_podcast_ids, [podcast.id]) do
        post podcast_youtube_credentials_url(podcast)

        assert_response :redirect
        assert_equal "accounts.google.com", URI.parse(response.location).host
      end
    end
  end

  test "removes a channel and revokes its grant" do
    credential = create(:youtube_credential, account_id: 123)
    revoke = stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 200, body: "{}")

    assert_difference "Youtube::Credential.count", -1 do
      delete podcast_youtube_credential_url(podcast, credential)
    end

    assert_requested revoke
    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "YouTube channel removed", flash[:notice]
  end

  test "keeps a channel that could not be revoked" do
    credential = create(:youtube_credential, account_id: 123)
    stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 500, body: "")

    assert_no_difference "Youtube::Credential.count" do
      delete podcast_youtube_credential_url(podcast, credential)
    end

    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "Unable to revoke access with Google. Please try again.", flash[:alert]
  end

  test "keeps a channel a feed publishes to" do
    credential = create(:youtube_credential, account_id: 123)
    create(:youtube_channel_feed_binding, feed: podcast.default_feed, credential: credential)
    revoke = stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 200, body: "{}")

    assert_no_difference "Youtube::Credential.count" do
      delete podcast_youtube_credential_url(podcast, credential)
    end

    assert_not_requested revoke
    assert_redirected_to podcast_integrations_url(podcast)
    assert_equal "Disconnect this channel from its feeds before removing it.", flash[:alert]
  end

  test "does not remove a channel from another account" do
    credential = create(:youtube_credential, account_id: 456)

    assert_no_difference "Youtube::Credential.count" do
      assert_raises ActiveRecord::RecordNotFound do
        delete podcast_youtube_credential_url(podcast, credential)
      end
    end
  end

  test "does not remove channels for a read only user" do
    credential = create(:youtube_credential, account_id: 123)

    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      assert_no_difference "Youtube::Credential.count" do
        delete podcast_youtube_credential_url(podcast, credential)
      end

      assert_response :forbidden
    end
  end
end
