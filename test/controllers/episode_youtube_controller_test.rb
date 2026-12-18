require "test_helper"

class EpisodeYoutubeControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:episode) { create(:hls_video_episode, podcast: podcast, title: "The Title", description: "<p>Hello <b>there</b></p>", published_at: 1.day.ago) }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:config) { create(:youtube_config, feed: feed, made_for_kids: true) }

  setup_current_user { build(:user, account_id: 123) }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    config
  end

  def save(attributes)
    patch episode_youtube_url(episode), params: {episode: {youtube_config_attributes: attributes}}
  end

  def details(overrides = {})
    {title: "The Title", description: "Hello there", made_for_kids: "", contains_synthetic_media: "", paid_product_placement: "", notify_subscribers: ""}.merge(overrides)
  end

  test "starts from the episode's own details and the feed's settings" do
    get episode_youtube_url(episode)

    assert_response :success
    assert_select "input[name='episode[youtube_config_attributes][title]'][value='The Title']"
    assert_select "textarea[name='episode[youtube_config_attributes][description]']", text: /Hello there/
    assert_select "select[name='episode[youtube_config_attributes][made_for_kids]'] option[selected]", text: "Use the feed's setting (Yes)"
    assert_select "select[name='episode[youtube_config_attributes][paid_product_placement]'] option[selected]", text: "Use the feed's setting (No)"
    assert_select "form[data-unsaved-changed-value=false] input[data-value-was='The Title']"
  end

  test "shows where the episode's videos stand" do
    config.update_column(:publish_after, 1.week.ago)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, failure_reason: "invalidMetadata", last_error: "The title is too long")

    get episode_youtube_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "The title is too long"
    assert_select "turbo-frame#youtube-statuses a[href='#{episode_youtube_path(episode)}']", text: "Write a title and description for YouTube"
  end

  test "has a tab on the episode" do
    get edit_episode_url(episode)

    assert_select "a[href='#{episode_youtube_path(episode)}']", text: "YouTube"
  end

  test "saves what was written for youtube" do
    save(details(title: "On YouTube", description: "Watch\r\nthis", paid_product_placement: "true", made_for_kids: "false"))

    assert_redirected_to episode_youtube_url(episode)
    saved = episode.reload.youtube_config
    assert_equal "On YouTube", saved.title
    assert_equal "Watch\nthis", saved.description
    assert_equal true, saved.paid_product_placement
    assert_equal false, saved.made_for_kids
    assert_nil saved.notify_subscribers
  end

  test "goes on following the episode where nothing was changed" do
    save(details(contains_synthetic_media: "true"))

    saved = episode.reload.youtube_config
    assert_nil saved.title
    assert_nil saved.description
    assert_equal true, saved.contains_synthetic_media

    episode.update!(title: "A New Title")
    assert_equal "A New Title", Youtube::Metadata.new(episode, feed).title
  end

  test "goes back to following the episode when a field is cleared" do
    episode.create_youtube_config!(title: "On YouTube", made_for_kids: false)

    save(details(title: ""))

    saved = episode.reload.youtube_config
    assert_nil saved.title
    assert_nil saved.made_for_kids
  end

  test "shows what youtube would not accept" do
    save(details(title: "a" * 101, description: "1 < 2"))

    assert_response :unprocessable_entity
    assert_select ".invalid-feedback", text: "Too long - use 100 characters or fewer"
    assert_select ".invalid-feedback", text: "Can't contain < or >"
    assert_nil episode.reload.youtube_config
  end

  test "does not accept an episode title that is too long for youtube" do
    episode.update_column(:title, "a" * 101)

    save(details(title: "a" * 101))

    assert_response :unprocessable_entity
    assert_select ".invalid-feedback", text: "Too long - use 100 characters or fewer"
  end

  test "offers the episode's image as the thumbnail when youtube takes it" do
    get episode_youtube_url(episode)

    assert_select "select[name='episode[youtube_config_attributes][thumbnail_source]']" do
      assert_select "option[selected]", text: "No custom thumbnail"
      assert_select "option[value=episode_image][disabled]"
      assert_select "option[value=upload]", text: "An image uploaded for YouTube"
    end

    create(:episode_image, episode: episode)
    get episode_youtube_url(episode)

    assert_select "option[value=episode_image]:not([disabled])", text: "The episode's image"
  end

  test "chooses the thumbnail" do
    create(:episode_image, episode: episode)

    save(details(thumbnail_source: "episode_image"))

    assert episode.reload.youtube_config.thumbnail_episode_image?
  end

  test "takes an image uploaded for youtube" do
    Episode.stub_any_instance(:copy_media, true) do
      patch episode_youtube_url(episode), params: {episode: {
        youtube_config_attributes: details(thumbnail_source: "upload"),
        youtube_thumbnails_attributes: {"0" => {id: "", original_url: "s3://uploads/thumb.png", size: "1234", _destroy: ""}}
      }}
    end

    assert_redirected_to episode_youtube_url(episode)
    thumbnail = episode.reload.youtube_thumbnails.first
    assert_equal "s3://uploads/thumb.png", thumbnail.original_url
    assert thumbnail.status_created?
    assert episode.youtube_config.thumbnail_upload?

    get episode_youtube_url(episode)
    assert_select "turbo-frame#episode-form-youtube-thumbnail a[data-controller=polling]"
    assert_select "turbo-frame#episode-form-youtube-thumbnail input[name*=caption]", count: 0
  end

  test "has the image copied once it is saved" do
    copies = 0

    Episode.stub_any_instance(:copy_media, -> { copies += 1 }) do
      save(details)
    end

    assert_equal 1, copies
  end

  test "shows the thumbnail and what it would take to delete it" do
    thumbnail = create(:youtube_thumbnail, episode: episode)
    episode.create_youtube_config!(thumbnail_source: "upload")

    get episode_youtube_url(episode)
    assert_select "turbo-frame#episode-form-youtube-thumbnail img[src='#{thumbnail.url}']"
    assert_select "turbo-frame#episode-form-youtube-thumbnail", text: /1280x720/

    get episode_youtube_url(episode, "episode[youtube_thumbnails_attributes][0][id]" => thumbnail.id, "episode[youtube_thumbnails_attributes][0][_destroy]" => "1")
    assert_select "turbo-frame#episode-form-youtube-thumbnail img", count: 0
    assert_select "turbo-frame#episode-form-youtube-thumbnail input[type=file]"
    refute thumbnail.reload.deleted?

    patch episode_youtube_url(episode), params: {episode: {youtube_thumbnails_attributes: {"0" => {id: thumbnail.id, _destroy: "true"}}}}
    assert thumbnail.reload.deleted?
  end

  test "says why an uploaded image cannot be a thumbnail" do
    create(:youtube_thumbnail, episode: episode, status: "invalid", width: 320)

    get episode_youtube_url(episode)

    assert_select "turbo-frame#episode-form-youtube-thumbnail .invalid-feedback", text: "Width must be at least 640 pixels"
  end

  test "shows a thumbnail youtube refused" do
    config.update_column(:publish_after, 1.week.ago)
    create(:youtube_thumbnail, episode: episode)
    episode.create_youtube_config!(thumbnail_source: "upload")
    create(:youtube_video, episode: episode, feed: feed, credential: credential, video_id: "vid1", status: :published,
      thumbnail_digest: episode.youtube_config.thumbnail_digest, thumbnail_error: "YouTube could not use this image as a thumbnail.")

    get episode_youtube_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "Thumbnail not set: YouTube could not use this image as a thumbnail."
  end

  test "publishes the podcast when something changed" do
    publishes = 0
    episode

    Podcast.stub_any_instance(:publish!, -> { publishes += 1 }) do
      save(details)
      assert_equal 0, publishes

      save(details(title: "On YouTube"))
      save(details(title: "On YouTube"))
      assert_equal 1, publishes

      save(details(title: "On YouTube", thumbnail_source: "upload"))
    end

    assert_equal 2, publishes
  end

  test "does not let a read only user save" do
    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      get episode_youtube_url(episode)
      assert_response :success
      assert_select "input[type=submit]:not(.d-none)", count: 0

      save(details(title: "On YouTube"))
      assert_response :forbidden
    end

    assert_nil episode.reload.youtube_config
  end

  test "is only for video episodes" do
    audio = create(:episode, podcast: podcast)

    get episode_youtube_url(audio)
    assert_response :forbidden

    get edit_episode_url(audio)
    assert_select "a[href='#{episode_youtube_path(audio)}']", count: 0
  end

  test "is only for podcasts with a youtube feed" do
    config.destroy!

    get episode_youtube_url(episode)

    assert_response :forbidden
  end

  test "is only for podcasts in the pilot" do
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production")) do
      get episode_youtube_url(episode)

      assert_response :forbidden
    end
  end
end
