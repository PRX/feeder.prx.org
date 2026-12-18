require "test_helper"

# the image a video episode's form takes to preview its video
class EpisodesControllerPreviewImageTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }
  let(:uploaded) { {"0" => {id: "", original_url: "s3://uploads/thumb.png", size: "1234", _destroy: ""}} }

  setup_current_user { build(:user, account_id: 123) }

  test "offers a preview image to upload, apart from the cover image" do
    create(:episode_image, episode: episode)

    get edit_episode_url(episode)

    assert_select "select[name*=thumbnail_source]", count: 0
    assert_select "turbo-frame#episode-form-preview-image" do
      assert_select "h2", text: "Preview Image"
      assert_select "input[type=file]"
      assert_select "img", count: 0
    end
  end

  test "takes an uploaded image" do
    Episode.stub_any_instance(:copy_media, true) do
      patch episode_url(episode), params: {episode: {preview_images_attributes: uploaded}}
    end

    assert_redirected_to edit_episode_url(episode)
    image = episode.reload.preview_images.first
    assert_equal "s3://uploads/thumb.png", image.original_url
    assert image.status_created?

    get edit_episode_url(episode)
    assert_select "turbo-frame#episode-form-preview-image a[data-controller=polling]"
    assert_select "turbo-frame#episode-form-preview-image input[name*=caption]", count: 0
  end

  test "shows the image and what it would take to delete it" do
    image = create(:episode_preview_image, episode: episode)
    marked = {"episode[preview_images_attributes][0][id]" => image.id, "episode[preview_images_attributes][0][_destroy]" => "1"}

    get edit_episode_url(episode)
    assert_select "turbo-frame#episode-form-preview-image img[src='#{image.url}']"
    assert_select "turbo-frame#episode-form-preview-image", text: /1280x720/
    assert_select "turbo-frame#episode-form-preview-image a[href='#{edit_episode_path(episode, marked)}']"

    get edit_episode_url(episode, marked)
    assert_select "turbo-frame#episode-form-preview-image img", count: 0
    assert_select "turbo-frame#episode-form-preview-image input[type=file]"
    refute image.reload.deleted?

    patch episode_url(episode), params: {episode: {preview_images_attributes: {"0" => {id: image.id, _destroy: "true"}}}}
    assert image.reload.deleted?
  end

  test "says why an uploaded image cannot be used" do
    create(:episode_preview_image, episode: episode, status: "invalid", width: 320)

    get edit_episode_url(episode)

    assert_select "turbo-frame#episode-form-preview-image .invalid-feedback", text: "Width must be at least 640 pixels"
  end

  test "is only for an episode with a video" do
    audio = create(:episode, podcast: podcast, published_at: nil, segment_count: 1)

    get edit_episode_url(audio)
    assert_response :success
    assert_select "turbo-frame#episode-form-preview-image", count: 0

    patch episode_url(audio), params: {episode: {subtitle: "Changed", preview_images_attributes: uploaded}}
    assert_equal "Changed", audio.reload.subtitle
    assert_empty audio.preview_images
  end

  test "does not let a read only user upload one" do
    ApplicationController.stub_any_instance(:prx_auth_token, build(:read_only_user, account_id: 123)) do
      get edit_episode_url(episode)
      assert_response :success
      assert_select "turbo-frame#episode-form-preview-image input[type=file]", count: 0

      patch episode_url(episode), params: {episode: {preview_images_attributes: uploaded}}
      assert_response :forbidden
    end

    assert_empty episode.reload.preview_images
  end
end
