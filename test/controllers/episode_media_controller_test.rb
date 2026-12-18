require "test_helper"

class EpisodeMediaControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:episode) { create(:episode, podcast: podcast, segment_count: 1, published_at: nil) }
  let(:params) { {ad_breaks: 2} }

  setup_current_user { build(:user, account_id: 123) }

  test "shows episode media" do
    get episode_media_path(episode)
    assert_response :success
  end

  test "has youtube's upload notice for a video episode in a youtube feed" do
    video = create(:hls_video_episode, podcast: podcast, published_at: nil)
    notice = /By clicking 'upload,' you certify that the content you are uploading complies with the YouTube Terms of Service/

    get episode_media_path(video)
    assert_select ".alert", text: notice, count: 0

    credential = create(:youtube_credential, account_id: 123, channel_id: "UC1")
    create(:youtube_channel_feed_binding, feed: podcast.default_feed, credential: credential)
    create(:youtube_config, feed: podcast.default_feed)

    get episode_media_path(video)
    assert_select "turbo-frame#episode-form-media .alert", text: notice
    assert_select ".alert a[href='https://www.youtube.com/t/terms']", text: "https://www.youtube.com/t/terms"

    get episode_media_path(video), headers: {"User-Agent" => "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1"}
    assert_select ".alert a[href='http://m.youtube.com/terms']", text: "http://m.youtube.com/terms"

    get episode_media_path(episode)
    assert_select ".alert", text: notice, count: 0

    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production")) do
      get episode_media_path(video)
      assert_select ".alert", text: notice, count: 0
    end
  end

  test "authorizes showing episode media" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    get episode_media_path(episode)
    assert_response :forbidden
  end

  test "updates episode media" do
    Episode.stub_any_instance(:copy_media, true) do
      patch episode_media_path(episode), params: {episode: params}
      assert_redirected_to episode_media_path(episode)

      assert_equal 3, episode.reload.segment_count
    end
  end

  test "segments uncut media into contents" do
    uncut = create(:uncut, episode: episode, status: "complete")

    # ad markers to match segment count
    params[:uncut_attributes] = {id: uncut.id, segmentation: "[[null, 1],[1, 2.3],[4,null]]"}

    Episode.stub_any_instance(:copy_media, true) do
      patch episode_media_path(episode), params: {episode: params}
      assert_redirected_to episode_media_path(episode)

      assert_equal 3, episode.reload.segment_count
      assert_equal 3, episode.contents.size
      assert_equal [[nil, 1], [1, 2.3], [4, nil]], uncut.reload.segmentation
    end
  end

  test "analyzes external media" do
    assert_nil episode.reload.enclosure_override_url
    assert_nil episode.external_media_resource

    ExternalMediaResource.stub_any_instance(:analyze_media, true) do
      patch episode_media_path(episode), params: {episode: {enclosure_override_url: "https://prx.org/a.mp3"}}
      assert_redirected_to episode_media_path(episode)
      assert_equal "https://prx.org/a.mp3", episode.reload.enclosure_override_url
      assert_equal "https://prx.org/a.mp3", episode.external_media_resource.original_url
    end
  end

  test "authorizes updating episode media" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    patch episode_media_path(episode), params: {episode: params}
    assert_response :forbidden
  end

  test "validates updating episode media" do
    patch episode_media_path(episode), params: {episode: {ad_breaks: ""}}
    assert_response :unprocessable_entity
  end
end
