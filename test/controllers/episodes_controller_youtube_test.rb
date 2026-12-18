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
      description: "Hello there", offered_description: "Hello there",
      thumbnail_source: "none", made_for_kids: "", paid_product_placement: ""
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
      assert_select "select[name='episode[ai_content]'] option[selected]", text: "Use the podcast's setting (Not declared)"
    end
    assert_select "[name='#{fields}[contains_synthetic_media]']", count: 0
    assert_select "[name='#{fields}[notify_subscribers]']", count: 0
    assert_select "[name='#{fields}[id]']", count: 0
    assert_select "a[href='#{episode_path(episode)}/youtube']", count: 0
  end

  test "offers a plain text description, out of the way" do
    get edit_episode_url(episode)

    assert_select "#plain-text-description .card-header", text: /Plain Text Description/
    assert_select "#plain-text-description-card.collapse:not(.show)" do
      assert_select "textarea[name='#{fields}[description]'][data-value-was='Hello there']", text: /Hello there/
      assert_select "label", text: "Plain Text Description"
      assert_select "input[type=hidden][name='#{fields}[offered_description]'][value='Hello there']"
    end
    assert_select "[name='#{fields}[title]']", count: 0
  end

  test "shows a plain text description that was written" do
    episode.create_youtube_config!(description: "Watch this")

    get edit_episode_url(episode)

    assert_select "#plain-text-description-card.collapse.show" do
      assert_select "textarea[name='#{fields}[description]']", text: /Watch this/
      assert_select "input[name='#{fields}[offered_description]']", count: 0
    end
  end

  test "has nothing for youtube on the form of an audio episode" do
    audio = create(:episode, podcast: podcast, published_at: nil, segment_count: 1)

    get edit_episode_url(audio)

    assert_response :success
    assert_select "[name^='episode[youtube']", count: 0
    assert_select ".card", text: /Content Declarations/ do
      assert_select "select", count: 2
      assert_select "select[name='episode[explicit_option]']"
      assert_select "select[name='episode[ai_content]']"
    end
  end

  test "saves what was written for youtube" do
    save(details(description: "Watch\r\nthis", paid_product_placement: "true", made_for_kids: "false"))

    assert_redirected_to edit_episode_url(episode)
    saved = episode.reload.youtube_config
    assert_equal "Watch\nthis", saved.description
    assert_equal true, saved.paid_product_placement
    assert_equal false, saved.made_for_kids
  end

  test "goes on following the episode where nothing was changed" do
    save(details(paid_product_placement: "true"))

    saved = episode.reload.youtube_config
    assert_nil saved.description
    assert_equal true, saved.paid_product_placement
  end

  test "discloses ai-generated content to youtube from the episode's own answer" do
    podcast.update!(ai_content: false)

    save(details, ai_content: "true")

    assert_equal true, episode.reload.ai_content
    assert Youtube::Metadata.new(episode, feed).contains_synthetic_media

    save(details, ai_content: "")

    assert_nil episode.reload.ai_content
    refute Youtube::Metadata.new(episode, feed).contains_synthetic_media
  end

  test "goes on following the episode when its own description changes in the same save" do
    save(details, description: "<p>New words</p>")

    assert_redirected_to edit_episode_url(episode)
    assert_nil episode.reload.youtube_config.description
    assert_equal "New words", Youtube::Metadata.new(episode, feed).description
  end

  test "keeps a plain text description when the episode's own changes" do
    episode.create_youtube_config!(description: "Watch this")

    save(details(description: "Watch this").except(:offered_description), description: "<p>New words</p>")

    assert_equal "Watch this", episode.reload.youtube_config.description
    assert_equal "<p>New words</p>", episode.description
  end

  test "goes back to following the episode when the plain text description is cleared" do
    episode.create_youtube_config!(description: "Watch this", made_for_kids: false)

    save(details(description: "").except(:offered_description))

    saved = episode.reload.youtube_config
    assert_nil saved.description
    assert_nil saved.made_for_kids
  end

  test "shows what youtube would not accept" do
    save(details(description: "1 < 2"))

    assert_response :unprocessable_entity
    assert_select "#plain-text-description-card.collapse.show .invalid-feedback", text: "Can't contain < or >"
    assert_nil episode.reload.youtube_config
  end

  test "does not hold up the episode over a description youtube would refuse" do
    episode.update_column(:description, "<p>1 &lt; 2</p>")

    save(details(description: "1 < 2", offered_description: "1 < 2"), subtitle: "Changed")

    assert_redirected_to edit_episode_url(episode)
    assert_equal "Changed", episode.reload.subtitle
    assert_nil episode.youtube_config.description
  end

  test "points to the plain text description when youtube would refuse the episode's own" do
    config.update_column(:publish_after, 1.week.ago)
    episode.update_column(:description, "<p>1 &lt; 2</p>")
    create(:youtube_video, episode: episode, feed: feed, credential: credential, failure_reason: "invalidMetadata", last_error: "The description has a < or >")

    get edit_episode_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "The description has a < or >"
    assert_select "turbo-frame#youtube-statuses a[href='#{edit_episode_path(episode, anchor: "plain-text-description")}']", text: "Write a plain text description"
    assert_select "#plain-text-description #plain-text-description-card.collapse.show"
  end

  test "leaves a title youtube would refuse to the episode's own title" do
    config.update_column(:publish_after, 1.week.ago)
    episode.update_column(:title, "a" * 101)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, failure_reason: "invalidMetadata", last_error: "The title is too long")

    get edit_episode_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "The title is too long"
    assert_select "turbo-frame#youtube-statuses a[href*='plain-text-description']", count: 0
    assert_select "#plain-text-description-card.collapse:not(.show)"
  end

  test "offers the episode's image as the thumbnail when youtube takes it" do
    get edit_episode_url(episode)

    assert_select "select[name='#{fields}[thumbnail_source]']" do
      assert_select "option[selected]", text: "No preview image"
      assert_select "option[value=episode_image][disabled]"
      assert_select "option[value=upload]", text: "An uploaded image"
    end
    assert_select "label", text: "Preview Image"

    create(:episode_image, episode: episode)
    get edit_episode_url(episode)

    assert_select "option[value=episode_image]:not([disabled])", text: "The episode's cover image"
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

      save(details(description: "Watch this"))
      assert_response :forbidden
    end

    assert_nil episode.reload.youtube_config
  end

  test "takes nothing for youtube on an audio episode" do
    audio = create(:episode, podcast: podcast, published_at: nil, segment_count: 1)

    patch episode_url(audio), params: {episode: {subtitle: "Changed", youtube_config_attributes: details(description: "Watch this")}}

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
