require "test_helper"

describe Youtube::UploadVideoJob do
  include ActiveJob::TestHelper

  let(:episode) { create(:hls_video_episode, published_at: 1.day.ago) }
  let(:feed) { episode.podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: episode.podcast.account_id, channel_id: "UC1") }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:video) { Youtube::Video.create_for!(episode, feed) }
  let(:s3) { Aws::S3::Client.new(stub_responses: true) }
  let(:data) { "0123456789" }
  let(:session_uri) { "https://youtube.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&upload_id=abc" }
  let(:upload_url) { Youtube::ResumableUpload::UPLOAD_URL }
  let(:json) { {"Content-Type" => "application/json"} }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    config
    s3.stub_responses(:head_object, content_length: data.bytesize)
    s3.stub_responses(:get_object, body: data)
  end

  def perform(record = video)
    ApplicationJob.stub(:s3_client, s3) do
      Youtube::UploadVideoJob.perform_now(record)
    end
  end

  # Where feeder has the video, read afresh
  def state
    video.reload.youtube_episode.status
  end

  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  def stub_start(status: 200, reason: nil)
    body = reason ? {error: {message: "Refused", errors: [{reason: reason}]}}.to_json : ""
    stub_request(:post, upload_url).with(query: hash_including(uploadType: "resumable"))
      .to_return(status: status, body: body, headers: {"Location" => ((status == 200) ? session_uri : nil)}.compact)
  end

  def stub_finish
    resource = {id: "vid123", status: {uploadStatus: "uploaded", privacyStatus: "public"}}
    stub_request(:put, session_uri).to_return(status: 201, body: resource.to_json)
  end

  # Stands in for the upload. Its methods are wrapped for the heartbeat,
  # and stub_any_instance does not put a wrapped method back.
  def stub_upload(run, &block)
    upload = Object.new
    upload.define_singleton_method(:run) { |deadline:| run.respond_to?(:call) ? run.call : run }
    Youtube::ResumableUpload.stub(:new, upload, &block)
  end

  def assert_no_upload
    assert_not_requested :post, upload_url, query: hash_including({})
    assert_not_requested :put, session_uri
  end

  it "uploads the video" do
    start = stub_start
    finish = stub_finish

    perform

    assert_requested start
    assert_requested finish
    assert_equal :processing, state
    assert_equal "vid123", video.video_id
    assert_nil video.job_id
    assert_nil video.heartbeat_at
    assert_no_enqueued_jobs only: Youtube::UploadVideoJob
  end

  it "carries on in another run when its time is up" do
    stub_upload(false) { perform }

    assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
    assert_nil video.reload.job_id
  end

  it "leaves the video to the job that owns it" do
    assert Youtube::Video.find(video.id).claim("other-job")

    perform

    assert_no_upload
    assert_equal :pending, state
    assert_equal "other-job", video.job_id
  end

  it "takes over a video whose job stopped beating" do
    assert Youtube::Video.find(video.id).claim("other-job")
    stub_start
    stub_finish

    travel_to Youtube::Video::HEARTBEAT_STALE_AFTER.from_now + 1.minute do
      perform
    end

    assert_equal :processing, state
    assert_nil video.job_id
  end

  it "records nothing once another job has taken the video over" do
    taken_over = lambda do
      Youtube::Video.where(id: video.id).update_all(job_id: "other-job", heartbeat_at: Time.current)
      raise Youtube::ApiError.new("Backend Error", status: 503)
    end

    stub_upload(taken_over) { perform }

    assert_equal "other-job", video.reload.job_id
    assert_nil video.last_error
    assert_equal 0, video.error_count
    assert_no_enqueued_jobs only: Youtube::UploadVideoJob
  end

  it "uploads a limited number of videos at once" do
    other = create(:youtube_video)
    assert other.claim("other-job")

    Youtube::UploadVideoJob.stub(:max_uploads, 1) do
      perform
    end

    assert_no_upload
    assert_nil video.reload.job_id
  end

  it "does nothing once the video has uploaded" do
    video.update!(video_id: "vid123")

    perform

    assert_no_upload
  end

  it "does nothing while the video waits to be retried" do
    video.update!(retry_after: 10.minutes.from_now)

    perform

    assert_no_upload
  end

  it "does not upload for a feed that stopped publishing" do
    config.update!(publish_enabled: false)

    perform

    assert_no_upload
    assert_equal :pending, state
  end

  it "does not upload through a credential that needs reconnecting" do
    credential.mark_revoked!

    perform

    assert_no_upload
    assert_equal :pending, state
  end

  it "notes a credential that google no longer honors" do
    credential.update!(access_token_expires_at: 1.minute.ago)
    stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 400, body: {error: "invalid_grant"}.to_json)

    perform

    assert credential.reload.revoked?
    assert_equal :pending, state
    assert_equal "The YouTube channel needs reconnecting.", video.last_error
    assert_nil video.job_id
  end

  it "abandons a video whose episode has a new file" do
    video.update!(upload_session_uri: session_uri)
    video.youtube_episode.update_delivery_status(source_url: "http://some/older-file.mp4")

    perform

    assert_no_upload
    assert_empty Youtube::Video.where(id: video.id)
    assert_nil Youtube::EpisodeDeliveryStatus.current(episode, channel_id: "UC1")
  end

  it "abandons a video whose episode was unpublished or left the feed" do
    video
    episode.update_column(:published_at, nil)

    perform

    assert_no_upload
    assert_empty Youtube::Video.where(id: video.id)

    episode.update_column(:published_at, 1.day.ago)
    other = Youtube::Video.create_for!(episode, feed)
    episode.update!(feeds: [])

    perform(other)

    assert_empty Youtube::Video.where(id: other.id)
  end

  it "finishes an upload that started before its episode was unpublished" do
    video.update!(upload_session_uri: session_uri)
    episode.update_column(:published_at, nil)
    finish = stub_finish

    perform

    assert_requested finish, at_least_times: 1
    assert_equal :processing, state
  end

  describe "quota" do
    it "waits for the quota to reset" do
      with_cache do
        resets = Youtube::Quota.exhaust!(:uploads)

        perform

        assert_no_upload
        assert_equal resets.to_i, video.reload.retry_after.to_i
        assert_equal :pending, state
      end
    end

    it "finishes an upload that started before the quota ran out" do
      video.update!(upload_session_uri: session_uri)
      finish = stub_finish

      with_cache do
        Youtube::Quota.exhaust!(:uploads)
        perform
      end

      assert_requested finish
      assert_equal :processing, state
    end

    it "stops every upload when youtube says the quota is used up" do
      stub_start(status: 403, reason: "quotaExceeded")

      with_cache do
        perform

        assert Youtube::Quota.exhausted?(:uploads)
        assert_equal Youtube::Quota.exhausted_until(:uploads).to_i, video.reload.retry_after.to_i
      end
      assert_equal :pending, state
      assert_match(/quotaExceeded/, video.last_error)
      assert_equal 0, video.error_count
    end

    it "waits when the channel reaches its own limit" do
      stub_start(status: 400, reason: "uploadLimitExceeded")

      with_cache do
        freeze_time do
          perform

          refute Youtube::Quota.exhausted?(:uploads)
          assert_equal 6.hours.from_now, video.reload.retry_after
        end
      end
      assert_equal :pending, state
    end
  end

  describe "errors" do
    it "retries later when youtube has a problem" do
      stub_start(status: 503)

      freeze_time do
        perform

        assert_equal :pending, state
        assert_equal 2.minutes.from_now, video.retry_after
        assert_equal 1, video.error_count
        assert_equal "YouTube returned 503", video.last_error
      end
    end

    it "retries later when youtube cannot be reached" do
      stub_request(:post, upload_url).with(query: hash_including({})).to_timeout

      perform

      assert_equal :pending, state
      assert video.waiting?
      assert_equal 1, video.error_count
    end

    it "retries later when the file cannot be read" do
      stub_start
      s3.stub_responses(:get_object, "ServiceUnavailable")

      perform

      assert_equal :uploading, state
      assert video.waiting?
      assert_equal session_uri, video.upload_session_uri
    end

    it "refreshes a token that youtube turned down" do
      stub_start(status: 401, reason: "authError")

      perform

      assert video.reload.waiting?
      assert_nil credential.reload.access_token_expires_at
      assert credential.active?
    end

    it "fails for a reason that a retry will not fix" do
      stub_start(status: 400, reason: "invalidCategoryId")

      perform

      assert_equal :failed, state
      assert_equal "invalidCategoryId", video.failure_reason
      assert_equal "invalidCategoryId: Refused", video.last_error
      assert_nil video.retry_after
    end

    it "fails when the file is missing" do
      s3.stub_responses(:head_object, "NotFound")

      perform

      assert_equal :failed, state
      assert_equal "sourceMissing", video.failure_reason
    end

    it "starts again when the upload session has expired" do
      video.update!(upload_session_uri: session_uri, bytes_uploaded: 4)
      stub_request(:put, session_uri).to_return(status: 404)

      perform

      assert_nil video.reload.upload_session_uri
      assert_equal 0, video.bytes_uploaded
      assert video.waiting?
      assert_equal :pending, state
    end
  end

  describe "checks before uploading" do
    it "does not upload metadata that youtube would refuse" do
      episode.update_column(:title, "a" * 101)

      perform

      assert_no_upload
      assert_equal :failed, state
      assert_equal "invalidMetadata", video.failure_reason
      assert_equal "The title is longer than YouTube's 100 characters", video.last_error
    end

    it "uploads once the episode has a plain text description that youtube accepts" do
      episode.update_column(:description, "<p>1 &lt; 2</p>")
      episode.create_youtube_config!(description: "1 is less than 2")
      start = stub_start
      stub_finish

      perform

      assert_requested start
      assert_equal :processing, state
    end

    it "does not upload a video too long for the channel" do
      credential.update!(long_uploads_status: "eligible")
      episode.uncut.update_column(:duration, 16.minutes.to_i)
      channels = stub_request(:get, "https://youtube.googleapis.com/youtube/v3/channels").with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: [{id: "UC1", snippet: {title: "My Channel"}, status: {longUploadsStatus: "eligible"}}]}.to_json, headers: json)

      perform

      assert_requested channels
      assert_no_upload
      assert_equal :failed, state
      assert_equal "tooLong", video.failure_reason
    end

    it "uploads a long video once the channel has been verified" do
      credential.update!(long_uploads_status: "eligible")
      episode.uncut.update_column(:duration, 16.minutes.to_i)
      stub_request(:get, "https://youtube.googleapis.com/youtube/v3/channels").with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: [{id: "UC1", snippet: {title: "My Channel"}, status: {longUploadsStatus: "allowed"}}]}.to_json, headers: json)
      stub_start
      stub_finish

      perform

      assert credential.reload.long_uploads?
      assert_equal :processing, state
    end
  end
end
