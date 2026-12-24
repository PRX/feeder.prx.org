require "test_helper"

class EpisodeYoutubeStatusesControllerTest < ActionDispatch::IntegrationTest
  let(:podcast) { create(:podcast, prx_account_uri: "/api/v1/accounts/123") }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: 123, channel_id: "UC1") }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }

  setup_current_user { build(:user, account_id: 123) }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    create(:youtube_config, feed: feed).update_column(:publish_after, 1.week.ago)
  end

  def create_video(**attrs)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, **attrs)
  end

  test "authorizes the episode" do
    podcast.update_column(:prx_account_uri, "/api/v1/accounts/456")

    get episode_youtube_status_path(episode)

    assert_response :forbidden
  end

  test "shows the status without calling youtube" do
    create_video(video_id: "vid1", status: "published", privacy_status: "unlisted")

    get episode_youtube_status_path(episode)

    assert_response :success
    assert_select "turbo-frame#youtube-statuses .prx-badge-published", text: "Published"
    assert_select "turbo-frame#youtube-statuses a[href=?]", "https://www.youtube.com/watch?v=vid1", text: "View on YouTube"
    assert_select ".youtube-status-#{feed.id}", text: /Privacy:\s+Unlisted/
    assert_select "a[data-controller=polling]", count: 0
    assert_not_requested :any, /googleapis/
  end

  test "keeps asking while a video is uploading" do
    create_video(status: "uploading", bytes_uploaded: 500, source_size: 2000)

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-uploading", text: "Uploading"
    assert_select ".progress .progress-bar[aria-valuenow='25']", text: "25%"
    assert_select "turbo-frame#youtube-statuses a[data-controller=polling][href=?]", episode_youtube_status_path(episode)
  end

  test "shows what went wrong" do
    video = create_video(status: "failed", failure_reason: "tooLong", last_error: "This channel can only upload videos up to 15 minutes long.")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-too_long", text: "Too Long"
    assert_select ".text-danger", text: /15 minutes/

    video.update!(video_id: "vid1", failure_reason: nil, last_error: nil)
    video.youtube_episode.record_remote("id" => "vid1", "status" => {"uploadStatus" => "rejected", "rejectionReason" => "copyright"})

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-rejected", text: "Rejected"
    assert_select ".text-danger", text: "YouTube rejected the video (copyright)."
  end

  test "lists ad breaks and sections marked for removal" do
    episode.uncut.update_column(:segmentation, [[1.5, 60], [60, 300], [320, nil]])
    create_video(video_id: "vid1", status: "published", privacy_status: "public")

    get episode_youtube_status_path(episode)

    assert_select ".youtube-status-#{feed.id}", text: /Ad breaks to place in YouTube Studio:\s+00:01:00 and 00:05:00/
    assert_select ".youtube-status-#{feed.id}", text: /still in this video:\s+0:00 - 00:00:01 and 00:05:00 - 00:05:20/
  end

  test "explains statuses that need it" do
    episode.update_column(:published_at, 2.weeks.ago)

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-not_publishable", text: "Not Included"
    assert_select ".youtube-status-#{feed.id}", text: /before YouTube publishing was turned on/
  end

  test "offers to replace an outdated video" do
    create_video(video_id: "vid1", status: "published", privacy_status: "public", source_url: "http://some/older-file.mp4")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-outdated", text: "Outdated"
    assert_select "a[data-method=put][data-confirm][href=?]", episode_youtube_status_path(episode, feed_id: feed.id), text: "Replace on YouTube"
    assert_select ".status-text", text: /By clicking 'upload,' you certify that the content you are uploading complies with the YouTube Terms of Service/
  end

  test "offers to upload a failed video again" do
    create_video(status: "failed", failure_reason: "sourceMissing", last_error: "The video file could not be found.")

    get episode_youtube_status_path(episode)

    assert_select "a[data-method=put][href=?]", episode_youtube_status_path(episode, feed_id: feed.id), text: "Upload Again"
  end

  test "replaces a video" do
    old = create_video(video_id: "vid1", status: "published", privacy_status: "public", source_url: "http://some/older-file.mp4")

    # the pipeline follows the upload through
    assert_enqueued_with(job: StartPublishingPipelineJob, args: [episode.podcast]) do
      assert_enqueued_with(job: Youtube::UploadVideoJob) do
        put episode_youtube_status_path(episode, feed_id: feed.id)
      end
    end

    assert_redirected_to edit_episode_path(episode)
    assert_equal "The video is being uploaded to YouTube.", flash[:notice]
    assert old.reload.superseded_at
    assert_equal :pending, episode.youtube_video("UC1").youtube_episode.status

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-pending", text: "Pending"
    assert_select "a[href=?]", "https://www.youtube.com/watch?v=vid1", text: "video it replaces"
    assert_not_requested :any, /googleapis/
  end

  test "does not replace a video that is up to date" do
    video = create_video(video_id: "vid1", status: "published", privacy_status: "public")

    assert_no_enqueued_jobs(only: Youtube::UploadVideoJob) do
      put episode_youtube_status_path(episode, feed_id: feed.id)
    end

    assert_redirected_to edit_episode_path(episode)
    assert_equal "That video can't be uploaded to YouTube right now.", flash[:alert]
    assert_nil video.reload.superseded_at
  end

  test "authorizes replacing a video" do
    video = create_video(video_id: "vid1", status: "published", source_url: "http://some/older-file.mp4")
    podcast.update_column(:prx_account_uri, "/api/v1/accounts/456")

    put episode_youtube_status_path(episode, feed_id: feed.id)

    assert_response :forbidden
    assert_nil video.reload.superseded_at
  end

  test "is empty for an episode with nothing on youtube" do
    audio = create(:episode_with_media, podcast: podcast)

    get episode_youtube_status_path(audio)

    assert_response :success
    assert_select "turbo-frame#youtube-statuses .badge", count: 0
  end
end
