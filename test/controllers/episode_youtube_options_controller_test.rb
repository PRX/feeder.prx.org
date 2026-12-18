require "test_helper"

class EpisodeYoutubeOptionsControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:binding) { create(:youtube_channel_feed_binding, feed: feed, credential: credential, playlist_id: "PL1", playlist_title: "The Show") }
  let(:config) { create(:youtube_config, feed: feed, category_id: "22") }
  let(:playlists_url) { "https://youtube.googleapis.com/youtube/v3/playlists" }
  let(:categories_url) { "https://youtube.googleapis.com/youtube/v3/videoCategories" }
  let(:json) { {"Content-Type" => "application/json"} }
  let(:fields) { "episode[youtube_config_attributes]" }

  setup_current_user { build(:user, account_id: 123) }

  before do
    binding
    config
  end

  def stub_options(status: 200)
    playlists = [
      {id: "PL1", snippet: {title: "The Show", channelId: "UC1"}, status: {podcastStatus: "enabled"}},
      {id: "PL2", snippet: {title: "Extras", channelId: "UC1"}, status: {}}
    ]
    categories = [{id: "22", snippet: {title: "People & Blogs", assignable: true}}, {id: "24", snippet: {title: "Entertainment", assignable: true}}]
    stub_request(:get, playlists_url).with(query: hash_including(mine: "true"))
      .to_return(status: status, body: {items: playlists}.to_json, headers: json)
    stub_request(:get, categories_url).with(query: hash_including(part: "snippet"))
      .to_return(status: status, body: {items: categories}.to_json, headers: json)
  end

  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  test "loads the playlists of the episode's channel and youtube's categories" do
    stub_options

    with_cache { get episode_youtube_options_url(episode) }

    assert_response :success
    assert_select "turbo-frame#episode-form-youtube-options"
    assert_select "select[name='#{fields}[playlist_ids][UC1]']:not([disabled])" do
      assert_select "option[value=''][selected]", text: "Use the feed's setting (The Show)"
      assert_select "option[value='PL1']", text: "The Show (podcast)"
      assert_select "option[value='PL2']", text: "Extras"
    end
    assert_select "label", text: "Playlist"
    assert_select "select[name='#{fields}[category_id]']:not([disabled])" do
      assert_select "option[value=''][selected]", text: "Use the feed's setting (People & Blogs)"
      assert_select "option[value='24']", text: "Entertainment"
    end
    assert_select "input[type=hidden]", count: 0
  end

  test "selects what was chosen for the episode, and what the form has unsaved" do
    episode.create_youtube_config!(category_id: "24", playlist_ids: {"UC1" => "PL2"})
    stub_options

    with_cache { get episode_youtube_options_url(episode) }

    assert_select "select[name='#{fields}[playlist_ids][UC1]'] option[value='PL2'][selected]"
    assert_select "select[name='#{fields}[category_id]'] option[value='24'][selected]"

    with_cache { get episode_youtube_options_url(episode, category_id: "22", playlist_ids: {"UC1" => "PL1"}) }

    assert_select "select[name='#{fields}[playlist_ids][UC1]'].is-changed[data-value-was='PL2'] option[value='PL1'][selected]"
    assert_select "select[name='#{fields}[category_id]'] option[value='22'][selected]"
    assert_equal "24", episode.reload.youtube_config.category_id
  end

  test "keeps what was chosen selectable when youtube cannot be asked" do
    episode.create_youtube_config!(category_id: "24", playlist_ids: {"UC1" => "PL2"})
    stub_options(status: 500)

    with_cache { get episode_youtube_options_url(episode) }

    assert_response :success
    assert_select ".alert-danger", text: "Failed to load playlists and categories from YouTube."
    assert_select "select[name='#{fields}[playlist_ids][UC1]']:not([disabled]) option[value='PL2'][selected]"
    assert_select "select[name='#{fields}[category_id]'] option[value='24'][selected]"
  end

  test "is only for an episode that goes to a youtube channel" do
    binding.destroy!

    get episode_youtube_options_url(episode)

    assert_response :not_found
    assert_not_requested :get, playlists_url, query: hash_including({})
  end

  test "authorizes the lookup before calling youtube" do
    podcast.update_column(:prx_account_uri, "/api/v1/accounts/456")

    get episode_youtube_options_url(episode)

    assert_response :forbidden
    assert_not_requested :get, playlists_url, query: hash_including({})
  end
end
