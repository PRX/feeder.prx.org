require "test_helper"

class FeedYoutubeConnectionsControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:playlists_url) { "https://youtube.googleapis.com/youtube/v3/playlists" }
  let(:categories_url) { "https://youtube.googleapis.com/youtube/v3/videoCategories" }
  let(:json) { {"Content-Type" => "application/json"} }

  setup_current_user { build(:user, account_id: 123) }

  def stub_options(status: 200)
    playlists = [
      {id: "PL1", snippet: {title: "The Show", channelId: "UC1"}, status: {podcastStatus: "enabled"}},
      {id: "PL2", snippet: {title: "Extras", channelId: "UC1"}, status: {}}
    ]
    categories = [{id: "22", snippet: {title: "People & Blogs", assignable: true}}]
    stub_request(:get, playlists_url).with(query: hash_including(mine: "true"))
      .to_return(status: status, body: {items: playlists}.to_json, headers: json)
    stub_request(:get, categories_url).with(query: hash_including(part: "snippet"))
      .to_return(status: status, body: {items: categories}.to_json, headers: json)
  end

  def in_production(&block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production"), &block)
  end

  test "authorizes the lookup before calling YouTube" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    podcast.update_column(:prx_account_uri, "/api/v1/accounts/456")

    get podcast_feed_youtube_connection_url(podcast, feed)

    assert_response :forbidden
    assert_not_requested :get, playlists_url, query: hash_including({})
  end

  test "requires the feed to belong to the requested podcast" do
    other_podcast = create(:podcast)

    assert_raises ActiveRecord::RecordNotFound do
      get podcast_feed_youtube_connection_url(other_podcast, feed)
    end
  end

  test "loads the saved channel's playlists and categories" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential, playlist_id: "PL2", playlist_title: "Extras")
    stub_options

    get podcast_feed_youtube_connection_url(podcast, feed)

    assert_response :success
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(feed, :youtube_connection)}"
    assert_select 'select[name="feed[youtube_settings][playlist_id]"]:not([disabled])' do
      assert_select 'option[value="PL1"]', text: "The Show (podcast)"
      assert_select 'option[value="PL2"][selected]', text: "Extras"
    end
    assert_select 'select[name="feed[youtube_settings][category_id]"] option[value="22"]', text: "People & Blogs"
    assert_select 'input[type="hidden"][name="feed[youtube_settings][playlist_id]"]', count: 0
  end

  test "loads the options of a channel chosen in the form" do
    stub_options

    get podcast_feed_youtube_connection_url(podcast, feed, credential_id: credential.id, playlist_id: "", category_id: "22")

    assert_response :success
    assert_select 'select[name="feed[youtube_settings][playlist_id]"] option[value="PL1"]'
    assert_select 'select[name="feed[youtube_settings][category_id]"] option[value="22"][selected]'
  end

  test "does not load the options of another account's channel" do
    stranger = create(:youtube_credential, account_id: 456)

    get podcast_feed_youtube_connection_url(podcast, feed, credential_id: stranger.id)

    assert_response :success
    assert_select 'select[name="feed[youtube_settings][playlist_id]"] option[value]:not([value=""])', count: 0
    assert_not_requested :get, playlists_url, query: hash_including({})
  end

  test "keeps the saved selections when YouTube cannot be asked" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential, playlist_id: "PL2", playlist_title: "Extras")
    create(:youtube_config, feed: feed, category_id: "22")
    stub_options(status: 500)

    get podcast_feed_youtube_connection_url(podcast, feed)

    assert_response :success
    assert_select ".alert-danger", text: I18n.t("feeds.form_youtube_settings.lookup_failed")
    assert_select 'select[name="feed[youtube_settings][playlist_id]"] option[value="PL2"][selected]', text: "Extras"
    assert_select 'select[name="feed[youtube_settings][category_id]"] option[value="22"][selected]'
  end

  test "asks to reconnect a revoked channel without calling YouTube" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    credential.mark_revoked!

    get podcast_feed_youtube_connection_url(podcast, feed)

    assert_response :success
    assert_select ".alert-danger", text: I18n.t("feeds.form_youtube_settings.lookup_failed")
    assert_not_requested :get, playlists_url, query: hash_including({})
  end

  test "keeps a failed save's errors on the loaded fields" do
    stub_options

    get podcast_feed_youtube_connection_url(podcast, feed, credential_id: credential.id, playlist_id: "PLx",
      errors: {playlist_id: ["is not a playlist of this channel"]})

    assert_response :success
    assert_select 'select.is-invalid[name="feed[youtube_settings][playlist_id]"] option[value="PLx"][selected]'
    assert_select ".invalid-feedback", text: "Is not a playlist of this channel"
  end

  test "is not found for podcasts outside the pilot" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)

    in_production do
      get podcast_feed_youtube_connection_url(podcast, feed)
    end

    assert_response :not_found
    assert_not_requested :get, playlists_url, query: hash_including({})
  end

  test "is not found for megaphone feeds" do
    megaphone_feed = create(:megaphone_feed, podcast: podcast)

    get podcast_feed_youtube_connection_url(podcast, megaphone_feed)

    assert_response :not_found
  end
end
