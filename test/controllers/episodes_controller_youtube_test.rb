require "test_helper"

# what a video episode's form has for YouTube
class EpisodesControllerYoutubeTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:episode) { create(:hls_video_episode, podcast: podcast, title: "The Title", description: "<p>Hello <b>there</b></p>", published_at: 1.day.ago) }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:fields) { "episode[youtube_config_attributes]" }

  setup_current_user { build(:user, account_id: 123) }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    config
  end

  # what the form sends when nothing in it for YouTube was touched
  def details(overrides = {})
    {
      description: "Hello there", offered_description: "Hello there"
    }.merge(overrides)
  end

  def save(attributes, own = {})
    patch episode_url(episode), params: {episode: own.merge(youtube_config_attributes: attributes)}
  end

  test "has the episode's details for youtube on its form" do
    get edit_episode_url(episode)

    assert_response :success
    assert_select "textarea[name='#{fields}[description]']"
    assert_select "[name='#{fields}[made_for_kids]']", count: 0
    assert_select "[name='#{fields}[paid_product_placement]']", count: 0
    assert_select "[name='#{fields}[contains_synthetic_media]']", count: 0
    assert_select "[name='#{fields}[notify_subscribers]']", count: 0
    assert_select "[name='#{fields}[id]']", count: 0
    assert_select "a[href='#{episode_path(episode)}/youtube']", count: 0
  end

  test "has a card for the youtube options of an episode that goes to a channel" do
    config.update!(privacy_status: "public")
    episode.create_youtube_config!(category_id: "24", playlist_ids: {"UC1" => "PL2"})

    get edit_episode_url(episode)

    assert_select ".card", text: /YouTube/ do
      assert_select "select[name='#{fields}[privacy_status]']" do
        assert_select "option[value=''][selected]", text: "Use the feed's setting (Public)"
        assert_select "option[value=unlisted]", text: "Unlisted"
      end
      assert_select "label", text: "Visibility"
      assert_select "turbo-frame#episode-form-youtube-options[loading=lazy][src*='/youtube_options?category_id=24']" do
        assert_select "select[name='#{fields}[playlist_ids][UC1]'][disabled] option[value='PL2'][selected]"
        assert_select "input[type=hidden][name='#{fields}[playlist_ids][UC1]'][value='PL2']"
        assert_select "select[name='#{fields}[category_id]'][disabled] option[value='24'][selected]"
        assert_select "input[type=hidden][name='#{fields}[category_id]'][value='24']"
      end
    end
  end

  test "saves the visibility, category and playlist chosen for the episode" do
    save(details(privacy_status: "unlisted", category_id: "24", playlist_ids: {"UC1" => "PL2"}))

    assert_redirected_to edit_episode_url(episode)
    saved = episode.reload.youtube_config
    assert_equal "unlisted", saved.privacy_status
    assert_equal "24", saved.category_id
    assert_equal({"UC1" => "PL2"}, saved.playlist_ids)

    save(details(privacy_status: "", category_id: "", playlist_ids: {"UC1" => ""}))

    saved = episode.reload.youtube_config
    assert_nil saved.privacy_status
    assert_nil saved.category_id
    assert_empty saved.playlist_ids
  end

  test "has no youtube card for an episode that goes to no channel" do
    Youtube::ChannelFeedBinding.where(feed: feed).destroy_all

    get edit_episode_url(episode)

    assert_response :success
    assert_select "turbo-frame#episode-form-youtube-options", count: 0
    assert_select "[name='#{fields}[privacy_status]']", count: 0
    assert_select "textarea[name='#{fields}[description]']"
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
      assert_select "select", count: 4
    end
  end

  test "saves what was written for youtube" do
    save(details(description: "Watch\r\nthis"))

    assert_redirected_to edit_episode_url(episode)
    assert_equal "Watch\nthis", episode.reload.youtube_config.description
  end

  test "goes on following the episode where nothing was changed" do
    save(details, subtitle: "Changed")

    assert_equal "Changed", episode.reload.subtitle
    assert_nil episode.youtube_config.description
  end

  test "declares to youtube what the episode says of its content, or else its podcast" do
    podcast.update!(ai_content: false, made_for_kids: true)

    save(details, ai_content: "true", made_for_kids: "false", paid_product_placement: "true")

    meta = Youtube::Metadata.new(episode.reload, feed)
    assert meta.contains_synthetic_media
    refute meta.made_for_kids
    assert meta.paid_product_placement

    save(details, ai_content: "", made_for_kids: "", paid_product_placement: "")

    meta = Youtube::Metadata.new(episode.reload, feed)
    refute meta.contains_synthetic_media
    assert meta.made_for_kids
    refute meta.paid_product_placement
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
    episode.create_youtube_config!(description: "Watch this")

    save(details(description: "").except(:offered_description))

    assert_nil episode.reload.youtube_config.description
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

  test "shows a thumbnail youtube refused" do
    config.update_column(:publish_after, 1.week.ago)
    thumbnail = create(:episode_preview_image, episode: episode)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, video_id: "vid1", status: :published,
      thumbnail_digest: thumbnail.digest, thumbnail_error: "YouTube could not use this image as a thumbnail.")

    get edit_episode_url(episode)

    assert_select "turbo-frame#youtube-statuses .text-danger", text: "Thumbnail not set: YouTube could not use this image as a thumbnail."
  end

  test "does not let a read only user save" do
    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      get edit_episode_url(episode)
      assert_response :success
      assert_select "textarea[name='#{fields}[description]'][disabled]"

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
    assert_select "turbo-frame#episode-form-preview-image"
  end

  test "is only for podcasts in the pilot" do
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production")) do
      get edit_episode_url(episode)

      assert_response :success
      assert_select "[name^='episode[youtube']", count: 0
    end
  end
end
