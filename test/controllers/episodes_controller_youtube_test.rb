require "test_helper"

# what a video episode's form has for YouTube
class EpisodesControllerYoutubeTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:episode) { create(:hls_video_episode, podcast: podcast, title: "The Title", description: "<p>Hello <b>there</b></p>", published_at: 1.day.ago) }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:config) { create(:youtube_config, feed: feed, made_for_kids: true) }
  let(:fields) { "episode[youtube_config_attributes]" }

  setup_current_user { build(:user, account_id: 123) }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    config
  end

  # what the form sends when nothing in it for YouTube was touched
  def details(overrides = {})
    {
      title: "The Title", description: "Hello there", offered_title: "The Title", offered_description: "Hello there",
      thumbnail_source: "none", made_for_kids: "", contains_synthetic_media: "", paid_product_placement: ""
    }.merge(overrides)
  end

  def save(attributes, own = {})
    patch episode_url(episode), params: {episode: own.merge(youtube_config_attributes: attributes)}
  end

  test "has the episode's details for youtube on its form" do
    get edit_episode_url(episode)

    assert_response :success
    assert_select ".card", text: /Content Declarations/ do
      assert_select "select[name='episode[explicit_option]']"
      assert_select "select[name='#{fields}[made_for_kids]'] option[selected]", text: "Use the feed's setting (Yes)"
      assert_select "select[name='#{fields}[paid_product_placement]'] option[selected]", text: "Use the feed's setting (No)"
      assert_select "select[name='#{fields}[contains_synthetic_media]']"
    end
    assert_select "[name='#{fields}[notify_subscribers]']", count: 0
    assert_select "[name='#{fields}[id]']", count: 0
    assert_select "a[href='#{episode_path(episode)}/youtube']", count: 0
  end

  test "offers a title and description for youtube, out of the way" do
    get edit_episode_url(episode)

    assert_select "#youtube-details-card.collapse:not(.show)" do
      assert_select "input[name='#{fields}[title]'][value='The Title'][data-value-was='The Title']"
      assert_select "textarea[name='#{fields}[description]']", text: /Hello there/
      assert_select "input[type=hidden][name='#{fields}[offered_title]'][value='The Title']"
      assert_select "input[type=hidden][name='#{fields}[offered_description]'][value='Hello there']"
    end
  end

  test "shows a title and description written for youtube" do
    episode.create_youtube_config!(title: "On YouTube")

    get edit_episode_url(episode)

    assert_select "#youtube-details-card.collapse.show" do
      assert_select "input[name='#{fields}[title]'][value='On YouTube']"
      assert_select "input[name='#{fields}[offered_title]']", count: 0
      assert_select "input[name='#{fields}[offered_description]'][value='Hello there']"
    end
  end

  test "leaves the form of an audio episode as it was" do
    audio = create(:episode, podcast: podcast, published_at: nil, segment_count: 1)

    get edit_episode_url(audio)

    assert_response :success
    assert_select "[name^='episode[youtube']", count: 0
    assert_select ".card", text: /Content Declarations/, count: 0
    assert_select ".col-6 select[name='episode[explicit_option]']"
  end

  test "saves what was written for youtube" do
    save(details(title: "On YouTube", description: "Watch\r\nthis", paid_product_placement: "true", made_for_kids: "false"))

    assert_redirected_to edit_episode_url(episode)
    saved = episode.reload.youtube_config
    assert_equal "On YouTube", saved.title
    assert_equal "Watch\nthis", saved.description
    assert_equal true, saved.paid_product_placement
    assert_equal false, saved.made_for_kids
    assert_nil saved.contains_synthetic_media
  end

  test "goes on following the episode where nothing was changed" do
    save(details(contains_synthetic_media: "true"))

    saved = episode.reload.youtube_config
    assert_nil saved.title
    assert_nil saved.description
    assert_equal true, saved.contains_synthetic_media
  end

  test "goes on following the episode when its own details change in the same save" do
    save(details, title: "A New Title", description: "<p>New words</p>")

    assert_redirected_to edit_episode_url(episode)
    saved = episode.reload.youtube_config
    assert_nil saved.title
    assert_nil saved.description
    assert_equal "A New Title", Youtube::Metadata.new(episode, feed).title
    assert_equal "New words", Youtube::Metadata.new(episode, feed).description
  end

  test "keeps what was written for youtube when the episode's own details change" do
    episode.create_youtube_config!(title: "On YouTube")

    save(details(title: "On YouTube").except(:offered_title), title: "A New Title")

    assert_equal "On YouTube", episode.reload.youtube_config.title
    assert_equal "A New Title", episode.title
  end

  test "goes back to following the episode when a field is cleared" do
    episode.create_youtube_config!(title: "On YouTube", made_for_kids: false)

    save(details(title: "").except(:offered_title))

    saved = episode.reload.youtube_config
    assert_nil saved.title
    assert_nil saved.made_for_kids
  end

  test "shows what youtube would not accept" do
    save(details(title: "a" * 101, description: "1 < 2"))

    assert_response :unprocessable_entity
    assert_select "#youtube-details-card.collapse.show" do
      assert_select ".invalid-feedback", text: "Too long - use 100 characters or fewer"
      assert_select ".invalid-feedback", text: "Can't contain < or >"
    end
    assert_nil episode.reload.youtube_config
  end

  test "does not hold up the episode over a title youtube would refuse" do
    episode.update_column(:title, "a" * 101)

    save(details(title: "a" * 101, offered_title: "a" * 101), subtitle: "Changed")

    assert_redirected_to edit_episode_url(episode)
    assert_equal "Changed", episode.reload.subtitle
    assert_nil episode.youtube_config.title
  end

  test "points to the title and description when youtube refused them" do
    config.update_column(:publish_after, 1.week.ago)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, failure_reason: "invalidMetadata", last_error: "The title is too long")

    get edit_episode_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "The title is too long"
    assert_select "turbo-frame#youtube-statuses a[href='#{edit_episode_path(episode, anchor: "youtube-details")}']", text: "Write a title and description for YouTube"
    assert_select "#youtube-details #youtube-details-card.collapse.show"
  end

  test "offers the episode's image as the thumbnail when youtube takes it" do
    get edit_episode_url(episode)

    assert_select "select[name='#{fields}[thumbnail_source]']" do
      assert_select "option[selected]", text: "No custom thumbnail"
      assert_select "option[value=episode_image][disabled]"
      assert_select "option[value=upload]", text: "An image uploaded for YouTube"
    end

    create(:episode_image, episode: episode)
    get edit_episode_url(episode)

    assert_select "option[value=episode_image]:not([disabled])", text: "The episode's image"
  end

  test "chooses the thumbnail" do
    create(:episode_image, episode: episode)

    save(details(thumbnail_source: "episode_image"))

    assert episode.reload.youtube_config.thumbnail_episode_image?
  end

  test "takes an image uploaded for youtube" do
    Episode.stub_any_instance(:copy_media, true) do
      patch episode_url(episode), params: {episode: {
        youtube_config_attributes: details(thumbnail_source: "upload"),
        youtube_thumbnails_attributes: {"0" => {id: "", original_url: "s3://uploads/thumb.png", size: "1234", _destroy: ""}}
      }}
    end

    assert_redirected_to edit_episode_url(episode)
    thumbnail = episode.reload.youtube_thumbnails.first
    assert_equal "s3://uploads/thumb.png", thumbnail.original_url
    assert thumbnail.status_created?
    assert episode.youtube_config.thumbnail_upload?

    get edit_episode_url(episode)
    assert_select "turbo-frame#episode-form-youtube-thumbnail a[data-controller=polling]"
    assert_select "turbo-frame#episode-form-youtube-thumbnail input[name*=caption]", count: 0
  end

  test "shows the thumbnail and what it would take to delete it" do
    thumbnail = create(:youtube_thumbnail, episode: episode)
    episode.create_youtube_config!(thumbnail_source: "upload")
    marked = {"episode[youtube_thumbnails_attributes][0][id]" => thumbnail.id, "episode[youtube_thumbnails_attributes][0][_destroy]" => "1"}

    get edit_episode_url(episode)
    assert_select "turbo-frame#episode-form-youtube-thumbnail img[src='#{thumbnail.url}']"
    assert_select "turbo-frame#episode-form-youtube-thumbnail", text: /1280x720/
    assert_select "turbo-frame#episode-form-youtube-thumbnail a[href='#{edit_episode_path(episode, marked)}']"

    get edit_episode_url(episode, marked)
    assert_select "turbo-frame#episode-form-youtube-thumbnail img", count: 0
    assert_select "turbo-frame#episode-form-youtube-thumbnail input[type=file]"
    refute thumbnail.reload.deleted?

    patch episode_url(episode), params: {episode: {youtube_thumbnails_attributes: {"0" => {id: thumbnail.id, _destroy: "true"}}}}
    assert thumbnail.reload.deleted?
  end

  test "says why an uploaded image cannot be a thumbnail" do
    create(:youtube_thumbnail, episode: episode, status: "invalid", width: 320)

    get edit_episode_url(episode)

    assert_select "turbo-frame#episode-form-youtube-thumbnail .invalid-feedback", text: "Width must be at least 640 pixels"
  end

  test "shows a thumbnail youtube refused" do
    config.update_column(:publish_after, 1.week.ago)
    create(:youtube_thumbnail, episode: episode)
    episode.create_youtube_config!(thumbnail_source: "upload")
    create(:youtube_video, episode: episode, feed: feed, credential: credential, video_id: "vid1", status: :published,
      thumbnail_digest: episode.youtube_config.thumbnail_digest, thumbnail_error: "YouTube could not use this image as a thumbnail.")

    get edit_episode_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "Thumbnail not set: YouTube could not use this image as a thumbnail."
  end

  test "does not let a read only user save" do
    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      get edit_episode_url(episode)
      assert_response :success
      assert_select "select[name='#{fields}[made_for_kids]'][disabled]"

      save(details(title: "On YouTube"))
      assert_response :forbidden
    end

    assert_nil episode.reload.youtube_config
  end

  test "takes nothing for youtube on an audio episode" do
    audio = create(:episode, podcast: podcast, published_at: nil, segment_count: 1)

    patch episode_url(audio), params: {episode: {subtitle: "Changed", youtube_config_attributes: details(title: "On YouTube")}}

    assert_equal "Changed", audio.reload.subtitle
    assert_nil audio.youtube_config
  end

  test "is only for podcasts with a youtube feed" do
    config.destroy!

    get edit_episode_url(episode)

    assert_response :success
    assert_select "[name^='episode[youtube']", count: 0
  end

  test "is only for podcasts in the pilot" do
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production")) do
      get edit_episode_url(episode)

      assert_response :success
      assert_select "[name^='episode[youtube']", count: 0
    end
  end
end
