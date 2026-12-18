require "test_helper"

describe Youtube::ResumableUpload do
  let(:episode) { create(:hls_video_episode, published_at: 1.day.ago) }
  let(:feed) { episode.podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: episode.podcast.account_id, channel_id: "UC1") }
  let(:video) { Youtube::Video.create_for!(episode, feed) }
  let(:s3) { Aws::S3::Client.new(stub_responses: true) }
  let(:data) { "0123456789" }
  let(:session_uri) { "https://youtube.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&upload_id=abc" }
  let(:upload) { Youtube::ResumableUpload.new(video, s3_client: s3, chunk_size: 4) }
  let(:resource) { {id: "vid123", status: {uploadStatus: "uploaded", privacyStatus: "public"}} }
  let(:stale) { Youtube::Video::HEARTBEAT_STALE_AFTER.from_now + 1.minute }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    create(:youtube_config, feed: feed, category_id: "22")
    s3.stub_responses(:head_object, content_length: data.bytesize)
    s3.stub_responses(:get_object, ->(context) {
      first, last = context.params[:range].scan(/\d+/).map(&:to_i)
      {body: data[first..last]}
    })
    # an upload is run by the job that owns the video
    video.claim("job-1")
  end

  def stub_start(status: 200, body: "", &block)
    stub_request(:post, Youtube::ResumableUpload::UPLOAD_URL)
      .with(query: {uploadType: "resumable", part: "snippet,status,paidProductPlacementDetails", notifySubscribers: "true"}, &block)
      .to_return(status: status, body: body, headers: {"Location" => ((status == 200) ? session_uri : nil)}.compact)
  end

  def stub_chunk(range, body: nil, status: 308, received: nil)
    request = {headers: {"Content-Range" => "bytes #{range}/10", "Authorization" => "Bearer access-token"}}
    request[:body] = body if body
    response = (status == 308) ? {status: 308, headers: {"Range" => ("bytes=0-#{received}" if received)}.compact} : {status: status, body: resource.to_json}
    stub_request(:put, session_uri).with(request).to_return(response)
  end

  def facade
    video.reload.youtube_episode
  end

  def out_of_time(deadline)
    travel_to(deadline)
    true
  end

  it "uploads the file in chunks" do
    start = stub_start do |req|
      json = JSON.parse(req.body)
      req.headers["Authorization"] == "Bearer access-token" &&
        req.headers["X-Upload-Content-Length"] == "10" &&
        req.headers["X-Upload-Content-Type"] == "video/mp4" &&
        req.headers["Content-Type"] == "application/json; charset=UTF-8" &&
        json.dig("snippet", "title") == episode.title &&
        json.dig("snippet", "categoryId") == "22" &&
        json.dig("status", "privacyStatus") == "public" &&
        json.dig("status", "selfDeclaredMadeForKids") == false &&
        json.dig("paidProductPlacementDetails", "hasPaidProductPlacement") == false
    end
    chunks = [
      stub_chunk("0-3", body: "0123", received: 3),
      stub_chunk("4-7", body: "4567", received: 7),
      stub_chunk("8-9", body: "89", status: 201)
    ]

    assert upload.run(deadline: 1.minute.from_now)

    assert_requested start
    chunks.each { |chunk| assert_requested chunk }
    assert facade.processing?
    assert_equal "vid123", video.video_id
    assert_equal 10, video.bytes_uploaded
    assert_equal "uploaded", facade.upload_status
    assert_equal "public", facade.privacy_status
    assert_equal "vid123", facade.sync_log.external_id
    assert_equal "UC1", facade.sync_log.external_show_id
    assert facade.delivery_status.uploaded?
    refute facade.delivery_status.delivered?
    assert_equal Youtube::Metadata.new(episode, feed).digest, video.metadata_digest
    assert_nil video.upload_session_uri
    assert_in_delta Time.current, video.uploaded_at, 5.seconds

    requests = s3.api_requests.map { |req| [req[:operation_name], req[:params][:bucket], req[:params][:key]] }.uniq
    assert_equal [[:head_object, "test-prx-feed", episode.uncut.path], [:get_object, "test-prx-feed", episode.uncut.path]], requests
  end

  it "notifies subscribers when the episode says to, over the feed's default" do
    episode.create_youtube_config!(notify_subscribers: false)
    start = stub_request(:post, Youtube::ResumableUpload::UPLOAD_URL).with(query: hash_including(notifySubscribers: "false"))
      .to_return(status: 200, headers: {"Location" => session_uri})

    refute upload.run(deadline: 1.minute.ago)

    assert_requested start
  end

  it "uploads an unreleased episode's video as private" do
    episode.update_column(:published_at, 1.day.from_now)
    start = stub_start { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "private" }

    refute upload.run(deadline: 1.minute.ago)

    assert_requested start
  end

  it "uploads as private until the feed's own release time" do
    feed.update_column(:episode_offset_seconds, 2.days.to_i)
    start = stub_start { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "private" }

    refute upload.run(deadline: 1.minute.ago)

    assert_requested start
  end

  it "stops when youtube takes none of a chunk" do
    stub_start
    first = stub_chunk("0-3", received: 3)
    stuck = stub_chunk("4-7", received: 3)

    err = assert_raises(Youtube::ApiError) { upload.run(deadline: 1.minute.from_now) }

    assert err.retryable?
    assert_requested first, times: 1
    assert_requested stuck, times: 1
    assert_equal 4, video.reload.bytes_uploaded
    assert_equal session_uri, video.upload_session_uri
  end

  it "saves the session when it runs out of time" do
    stub_start
    stub_chunk("0-3", received: 3)

    travel_to Time.current do
      deadline = 1.minute.from_now
      video.stub(:record_progress, ->(bytes) { out_of_time(deadline) && video.update_columns(bytes_uploaded: bytes) }) do
        refute upload.run(deadline: deadline)
      end
    end

    assert facade.uploading?
    refute facade.delivery_status.uploaded?
    assert_equal session_uri, video.upload_session_uri
    assert_equal 4, video.bytes_uploaded
    assert_nil video.video_id
  end

  describe "resuming" do
    before { video.update!(upload_session_uri: session_uri, bytes_uploaded: 4) }

    it "carries on from the byte youtube asks for" do
      query = stub_chunk("*", received: 7)
      rest = stub_chunk("8-9", body: "89", status: 201)

      assert upload.run(deadline: 1.minute.from_now)

      assert_requested query
      assert_requested rest
      assert_not_requested :post, Youtube::ResumableUpload::UPLOAD_URL, query: hash_including({})
      assert_equal "vid123", video.reload.video_id
    end

    it "starts from the first byte when youtube has none" do
      stub_chunk("*")
      first = stub_chunk("0-3", body: "0123", received: 3)

      travel_to Time.current do
        deadline = 1.minute.from_now
        video.stub(:record_progress, ->(_bytes) { out_of_time(deadline) }) do
          refute upload.run(deadline: deadline)
        end
      end

      assert_requested first
    end

    it "finishes when youtube already has the whole file" do
      stub_chunk("*", status: 200)

      assert upload.run(deadline: 1.minute.from_now)

      assert facade.processing?
      assert_equal "vid123", video.video_id
      assert_equal [:head_object], s3.api_requests.map { |req| req[:operation_name] }.uniq
    end

    it "reports an expired session" do
      stub_request(:put, session_uri).to_return(status: 404, body: "Not Found")

      assert_raises(Youtube::ResumableUpload::SessionExpired) { upload.run(deadline: 1.minute.from_now) }
    end

    it "stops when another job has taken the video over" do
      stub_chunk("*", received: 3)
      stub_chunk("4-7", received: 7)

      travel_to stale do
        assert Youtube::Video.find(video.id).claim("job-2")
        assert_raises(Youtube::Video::LostOwnershipError) { upload.run(deadline: 1.minute.from_now) }
      end
      assert_equal 4, video.reload.bytes_uploaded
    end

    it "leaves a finished upload to the job that took the video over" do
      stub_chunk("*", status: 200)

      travel_to stale do
        assert Youtube::Video.find(video.id).claim("job-2")
        assert_raises(Youtube::Video::LostOwnershipError) { upload.run(deadline: 1.minute.from_now) }
      end
      assert_nil video.reload.video_id
      refute facade.delivery_status.uploaded?
    end

    it "beats the heartbeat it is given before sending anything" do
      upload = Youtube::ResumableUpload.new(video, s3_client: s3, chunk_size: 4, heartbeat: -> { video.heartbeat! })

      travel_to stale do
        assert Youtube::Video.find(video.id).claim("job-2")
        assert_raises(Youtube::Video::LostOwnershipError) { upload.run(deadline: 1.minute.from_now) }
      end
      assert_not_requested :put, session_uri
    end

    it "asks again when youtube finishes without returning the video" do
      stub_request(:put, session_uri).to_return(status: 201, body: "")

      err = assert_raises(Youtube::ApiError) { upload.run(deadline: 1.minute.from_now) }

      assert err.retryable?
      assert_equal session_uri, video.reload.upload_session_uri
    end
  end

  it "raises youtube's reason when the upload is refused" do
    body = {error: {code: 403, message: "Quota exceeded", errors: [{reason: "quotaExceeded"}]}}
    stub_start(status: 403, body: body.to_json)

    err = assert_raises(Youtube::ApiError) { upload.run(deadline: 1.minute.from_now) }

    assert err.quota?
    assert_equal "Quota exceeded", err.message
    assert facade.pending?
    assert_nil video.upload_session_uri
  end

  it "raises server errors as retryable" do
    stub_start(status: 503, body: "Service Unavailable")

    err = assert_raises(Youtube::ApiError) { upload.run(deadline: 1.minute.from_now) }

    assert err.retryable?
    assert_equal "YouTube returned 503", err.message
  end
end
