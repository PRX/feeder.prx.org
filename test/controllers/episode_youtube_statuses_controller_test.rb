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

  # the help icon beside the status, which says what it means
  def assert_help(text)
    assert_select "turbo-frame#youtube-statuses a.prx-btn-help[data-bs-content=?]", text, count: 1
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
    assert_select "turbo-frame#youtube-statuses .prx-badge-complete", text: "Complete"
    assert_select "turbo-frame#youtube-statuses a[href=?]", "https://www.youtube.com/watch?v=vid1", text: "View on YouTube"
    assert_select "turbo-frame#youtube-statuses .prx-btn-help", count: 0
    assert_select "a[data-controller=polling]", count: 0
    assert_not_requested :any, /googleapis/
  end

  test "has the statuses of any integration, from the delivery status" do
    get episode_youtube_status_path(episode)
    assert_select ".prx-badge-new", text: "New"

    video = create_video(status: "uploading")
    get episode_youtube_status_path(episode)
    assert_select ".prx-badge-incomplete", text: "Incomplete"

    video.destroy!
    create_video(video_id: "vid1", status: "processing")
    get episode_youtube_status_path(episode)
    assert_select ".prx-badge-processing", text: "Processing"
    assert_select ".youtube-status-#{feed.id}", text: "View on YouTube"
  end

  test "keeps asking while a video is uploading" do
    create_video(status: "uploading", bytes_uploaded: 500, source_size: 2000)

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-incomplete", text: "Incomplete"
    assert_select "turbo-frame#youtube-statuses a[data-controller=polling][href=?]", episode_youtube_status_path(episode)
  end

  test "shows what went wrong" do
    video = create_video(status: "failed", failure_reason: "tooLong", last_error: "This channel can only upload videos up to 15 minutes long.")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-incomplete", text: "Incomplete"
    assert_select ".text-danger", text: /15 minutes/

    video.update!(video_id: "vid1", failure_reason: nil, last_error: nil)
    video.youtube_episode.update_delivery_status(uploaded: true)
    video.youtube_episode.record_remote("id" => "vid1", "status" => {"uploadStatus" => "rejected", "rejectionReason" => "copyright"})

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-error", text: "Error"
    assert_select ".text-danger", text: "YouTube rejected the video (copyright)."
  end

  test "is disconnected when the channel needs reconnecting" do
    create_video(video_id: "vid1", status: "published", source_url: "http://some/older-file.mp4")
    credential.mark_revoked!

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-disconnected", text: "Disconnected"
    assert_select "a[href=?]", "https://www.youtube.com/watch?v=vid1", text: "View on YouTube"
    assert_select "a[data-method=put]", count: 0
    assert_select "a[data-controller=polling]", count: 0
  end

  test "offers to replace an outdated video" do
    create_video(video_id: "vid1", status: "published", privacy_status: "public", source_url: "http://some/older-file.mp4")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-outdated", text: "Outdated"
    assert_help "The episode's video file has changed since this video was uploaded."
    assert_select "a[data-method=put][data-confirm][href=?]", episode_youtube_status_path(episode, feed_id: feed.id), text: "Replace on YouTube"
    assert_select ".status-text", text: /By clicking 'upload,' you certify that the content you are uploading complies with the YouTube Terms of Service/
  end

  test "says an episode from before the feed began publishing is not included" do
    episode.update!(published_at: 1.month.ago)

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-not_publishable", text: "Not Included for Publishing"
    assert_help "Released before YouTube publishing was turned on for this feed, so it is not published to YouTube."
    assert_select "a[data-controller=polling]", count: 0
  end

  test "says a video is no longer on youtube" do
    create_video(video_id: "vid1", status: "missing")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-missing", text: "Missing"
    assert_help "This video is no longer on YouTube."
    assert_select "a[data-method=put]", text: "Upload Again"
  end

  test "says a video is private, and why" do
    video = create_video(video_id: "vid1", status: "archived")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-archived", text: "Archived"
    assert_help "Private on YouTube, because the episode is not in this feed."

    video.destroy!
    create_video(video_id: "vid1", status: "published", privacy_status: "private")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-archived", text: "Archived"
    assert_help "This video was made private on YouTube."
  end

  test "keeps an error ahead of an outdated video" do
    create_video(video_id: "vid1", status: "rejected", rejection_reason: "copyright", source_url: "http://some/older-file.mp4")

    get episode_youtube_status_path(episode)

    assert_select ".prx-badge-error", text: "Error"
    assert_select ".prx-btn-help", count: 0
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

    assert_select ".prx-badge-incomplete", text: "Incomplete"
    assert_select "a[data-controller=polling]"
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
