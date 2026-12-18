require "test_helper"

class EpisodesControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:episode) { create(:episode, podcast: podcast, published_at: nil, segment_count: 1) }
  let(:params) { {title: "title", description: "description"} }

  setup_current_user { build(:user, account_id: 123) }

  test "should get index" do
    get episodes_url
    assert_response :success
  end

  test "should get new" do
    get new_podcast_episode_url(podcast)
    assert_response :success
  end

  test "has its content declarations on a card with explicit" do
    podcast.update!(made_for_kids: false)

    get edit_episode_url(episode)

    assert_select ".card", text: /Content Declarations/ do
      assert_select "select", count: 4
      assert_select "select[name='episode[explicit_option]'] option[selected][value=inherit]", text: "Use the podcast's setting (Explicit)"
      assert_select "select[name='episode[ai_content]'] option[selected]", text: "Use the podcast's setting (Not declared)"
      assert_select "select[name='episode[made_for_kids]'] option[selected]", text: "Use the podcast's setting (No)"
      assert_select "select[name='episode[paid_product_placement]'] option[selected]", text: "Use the podcast's setting (Not declared)"
      assert_select "label", text: "Made for Kids"
      assert_select "label", text: "Paid Promotion"
    end
  end

  test "declares made for kids and paid promotion, or leaves them to the podcast" do
    patch episode_url(episode), params: {episode: {made_for_kids: "true", paid_product_placement: "false"}}

    assert_equal true, episode.reload.made_for_kids
    assert_equal false, episode.paid_product_placement

    patch episode_url(episode), params: {episode: {made_for_kids: "", paid_product_placement: ""}}

    assert_nil episode.reload.made_for_kids
    assert_nil episode.paid_product_placement
  end

  test "declares ai-generated content, or leaves it to the podcast" do
    podcast.update!(ai_content: true)

    get edit_episode_url(episode)
    assert_select "select[name='episode[ai_content]'] option[selected][value='']", text: "Use the podcast's setting (Yes)"

    patch episode_url(episode), params: {episode: {ai_content: "false"}}
    assert_equal false, episode.reload.ai_content
    assert_equal false, episode.ai_content_with_default

    get edit_episode_url(episode)
    assert_select "select[name='episode[ai_content]'] option[selected][value='false']", text: "No"

    patch episode_url(episode), params: {episode: {ai_content: ""}}
    assert_nil episode.reload.ai_content
    assert_equal true, episode.ai_content_with_default
  end

  test "should create episode" do
    assert_difference("Episode.count") do
      post podcast_episodes_url(podcast), params: {episode: params}
    end

    assert_redirected_to edit_episode_url(Episode.last)
  end

  test "authorizes creating episodes" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    post podcast_episodes_url(podcast), params: {episode: params}
    assert_response :forbidden
  end

  test "validates creating episodes" do
    post podcast_episodes_url(podcast), params: {episode: params.merge(title: "")}
    assert_response :unprocessable_entity
  end

  test "redirects showing episodes" do
    get episode_url(episode)
    assert_redirected_to edit_episode_url(episode)

    episode.update(published_at: 10.minutes.ago)
    get episode_url(episode)
    assert_redirected_to episode_overview_url(episode)

    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    get episode_url(episode)
    assert_response :forbidden
  end

  test "authorizes episode overviews" do
    episode.update(published_at: 10.minutes.ago)
    get episode_overview_url(episode)
    assert_response :success

    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    get episode_overview_url(episode)
    assert_response :forbidden
  end

  test "renders overviews of draft episodes" do
    get episode_overview_url(episode)
    assert_response :success
    assert_select "p", text: "Draft"
    assert_select "iframe[src^=?]", "https://play.prx.org/preview?"
  end

  test "should get edit" do
    get edit_episode_url(episode)
    assert_response :success
  end

  test "renders Apple HLS status badges that refresh from Apple" do
    feed = create(:public_feed, podcast: podcast)
    episode.update!(feeds: [podcast.default_feed, feed])
    create(:apple_hls_config, show_feed_binding: create(:apple_show_feed_binding, feed: feed, apple_show_id: "show-1"))

    get edit_episode_url(episode)

    assert_response :success
    assert_select "turbo-frame#apple-hls-statuses", count: 0

    create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid)

    get edit_episode_url(episode)

    assert_response :success
    assert_select "turbo-frame#apple-hls-statuses[src=?] .prx-badge-not_published", episode_apple_hls_status_path(episode)
    assert_not_requested :any, /aardvark/
  end

  test "renders YouTube status badges" do
    video_episode = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)

    get edit_episode_url(video_episode)

    assert_response :success
    assert_select "turbo-frame#youtube-statuses", count: 0

    feed = podcast.default_feed
    create(:youtube_channel_feed_binding, feed: feed, credential: create(:youtube_credential, account_id: podcast.account_id))
    create(:youtube_config, feed: feed).update_column(:publish_after, 1.week.ago)

    get edit_episode_url(video_episode)

    assert_response :success
    assert_select "turbo-frame#youtube-statuses .prx-badge-pending", text: "Pending"
    assert_select "turbo-frame#youtube-statuses a[data-controller=polling][href=?]", episode_youtube_status_path(video_episode)
    assert_not_requested :any, /googleapis/
  end

  test "authorizes editing podcasts" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    get edit_episode_url(episode)
    assert_response :forbidden
  end

  test "should update episode" do
    Episode.stub_any_instance(:copy_media, true) do
      patch episode_url(episode), params: {episode: params}

      assert_redirected_to edit_episode_url(episode)
    end
  end

  test "authorizes updating episodes" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    patch episode_url(episode), params: {episode: params}
    assert_response :forbidden
  end

  test "validates updating episodes" do
    patch episode_url(episode), params: {episode: params.merge(title: "")}
    assert_response :unprocessable_entity
  end

  test "updates episode locations" do
    location = create(:location, owner: episode)
    attrs = {
      "0" => {id: location.id, name: "Austin, TX"},
      "1" => {name: "Hogwarts", rel: "subject"}
    }

    Episode.stub_any_instance(:copy_media, true) do
      patch episode_url(episode), params: {episode: params.merge(locations_attributes: attrs)}
      assert_redirected_to edit_episode_url(episode)
    end

    locations = episode.locations.reload.order(:id)
    assert_equal ["Austin, TX", "Hogwarts"], locations.map(&:name)
    assert_equal "R113314", locations.first.osm
    assert_nil locations.last.latitude
    assert_nil locations.last.longitude
  end

  test "validates episode locations" do
    attrs = {"0" => {name: "Hogwarts"}}
    patch episode_url(episode), params: {episode: params.merge(locations_attributes: attrs)}
    assert_response :unprocessable_entity
    assert_empty episode.locations.reload
  end

  test "optimistically locks updating episodes" do
    patch episode_url(episode), params: {episode: {lock_version: episode.lock_version - 1}}
    assert_response :conflict
  end

  test "should destroy episode" do
    assert episode

    assert_difference("Episode.count", -1) do
      delete episode_url(episode)
    end

    assert_redirected_to podcast_episodes_url(podcast)
  end

  test "authorizes destroying episodes" do
    podcast.update(prx_account_uri: "/api/v1/accounts/456")
    delete episode_url(episode)
    assert_response :forbidden
  end

  test "authorizes you aren't destroying published episodes" do
    episode.update(published_at: 1.hour.ago)

    # cannot delete published episode
    delete episode_url(episode)
    assert_response :forbidden

    # can delete once unpublished
    episode.update(published_at: 1.hour.from_now)
    delete episode_url(episode)
    assert_redirected_to podcast_episodes_url(podcast)
  end

  # Error Handling Tests

  test "shows apple integration error state when asset processing fails" do
    _apple_feed = create(:apple_feed, podcast: podcast, apple_show_id: "show-1")
    error_episode = create(:episode, podcast: podcast, published_at: 1.hour.ago, segment_count: 1)

    # Create delivery status showing uploaded but not delivered (processing state)
    create(:apple_episode_delivery_status, episode: error_episode, uploaded: true, delivered: false)

    # Create apple episode with error state
    api_response = build(:apple_episode_api_response,
      item_guid: error_episode.item_guid,
      apple_hosted_audio_state: Apple::Episode::AUDIO_ASSET_FAILURE)
    build(:apple_episode, feeder_episode: error_episode, api_response: api_response)

    get edit_episode_url(error_episode)
    assert_response :success
    assert_select ".prx-badge-error", text: /Error/
  end

  test "shows error badge when delivery file has validation errors" do
    _apple_feed = create(:apple_feed, podcast: podcast, apple_show_id: "show-1")
    error_episode = create(:episode, podcast: podcast, published_at: 1.hour.ago, segment_count: 1)

    # Create delivery status
    create(:apple_episode_delivery_status, episode: error_episode, uploaded: true, delivered: false)

    # Create apple episode without audio asset state (still indeterminate since file failed validation)
    api_response = build(:apple_episode_api_response,
      item_guid: error_episode.item_guid)
    apple_episode = build(:apple_episode, feeder_episode: error_episode, api_response: api_response)

    # Create podcast container, delivery, and delivery file with validation error
    container = create(:apple_podcast_container, episode: error_episode)
    delivery = create(:apple_podcast_delivery, episode: error_episode, podcast_container: container)
    pdf = create(:apple_podcast_delivery_file, episode: error_episode, podcast_delivery: delivery)

    # Update the sync log with validation error
    pdf.apple_sync_log.update!(**build(:podcast_delivery_file_api_response, asset_processing_state: "VALIDATION_FAILED"))
    apple_episode.podcast_delivery_files.reset

    get edit_episode_url(error_episode)
    assert_response :success
    assert_select ".prx-badge-error", text: /Error/
  end
end
