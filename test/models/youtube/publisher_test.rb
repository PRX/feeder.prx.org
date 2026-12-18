require "test_helper"

describe Youtube::Publisher do
  include ActiveJob::TestHelper

  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:binding) { create(:youtube_channel_feed_binding, feed: feed, credential: credential) }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }
  let(:publisher) { Youtube::Publisher.new(feed.reload) }

  let(:videos_url) { "https://youtube.googleapis.com/youtube/v3/videos" }
  let(:playlist_items_url) { "https://youtube.googleapis.com/youtube/v3/playlistItems" }
  let(:json) { {"Content-Type" => "application/json"} }

  before do
    binding
    config.update_column(:publish_after, 1.week.ago)
  end

  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  def digest(for_episode = episode)
    Youtube::Metadata.new(for_episode, feed).digest
  end

  def create_video(for_episode = episode, **attrs)
    defaults = {video_id: "vid-#{for_episode.id}", status: "published", privacy_status: "public", metadata_digest: digest(for_episode)}
    create(:youtube_video, episode: for_episode, feed: feed, credential: credential, **defaults.merge(attrs))
  end

  # Where feeder has the video of the upload's episode, read afresh
  def facade(video)
    video.reload.youtube_episode
  end

  def status(video)
    facade(video).status
  end

  # The upload has reached youtube, which has processed it
  def finish_upload(video, video_id, privacy: "public", published: false)
    video.update!(video_id: video_id, uploaded_at: Time.current, metadata_digest: digest(video.episode), published_at: (Time.current if published))
    remote = {"id" => video_id, "status" => {"uploadStatus" => "processed", "privacyStatus" => privacy}}
    video.youtube_episode.mark_as_uploaded!(remote)
    video.youtube_episode.record_remote(remote)
  end

  def replace!(video)
    publisher.replace!(video.youtube_episode)
  end

  def unfinished(run = publisher)
    run.unfinished.map(&:feeder_episode)
  end

  def resource(video, upload_status: "processed", privacy: nil)
    privacy ||= video.youtube_episode.privacy_status || "public"

    {
      id: video.video_id,
      snippet: {title: "Old Title", categoryId: "22", defaultLanguage: "en"},
      status: {uploadStatus: upload_status, privacyStatus: privacy, embeddable: true, license: "youtube", publicStatsViewable: true}
    }
  end

  def stub_list(*items, status: 200, body: nil)
    stub_request(:get, videos_url).with(query: hash_including(part: "snippet,status,processingDetails"))
      .to_return(status: status, body: body || {items: items}.to_json, headers: json)
  end

  def stub_update(part: nil, status: 200, reason: nil, &block)
    body = reason ? {error: {message: "Refused", errors: [{reason: reason}]}} : {id: "updated", status: {}}
    stub_request(:put, videos_url).with(query: part ? {part: part} : hash_including({}), &block)
      .to_return(status: status, body: body.to_json, headers: json)
  end

  def assert_no_api_calls
    assert_not_requested :get, videos_url, query: hash_including({})
    assert_not_requested :put, videos_url, query: hash_including({})
    assert_not_requested :post, playlist_items_url, query: hash_including({})
  end

  describe "queueing uploads" do
    it "queues an upload for a video episode released since publishing was enabled" do
      episode

      videos = publisher.publish!

      video = episode.youtube_video("UC1")
      assert_equal [video], videos
      assert_equal :pending, status(video)
      assert_equal feed, video.feed
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
      assert_no_api_calls
    end

    it "queues scheduled episodes, soonest first" do
      later = create(:hls_video_episode, podcast: podcast, published_at: 2.days.from_now)
      sooner = create(:hls_video_episode, podcast: podcast, published_at: 1.day.from_now)
      episode

      videos = publisher.publish!

      assert_equal [episode, sooner, later], videos.map(&:episode)
    end

    it "does not queue an episode twice" do
      episode
      publisher.publish!

      assert_no_difference "Youtube::Video.count" do
        assert_no_enqueued_jobs(only: Youtube::UploadVideoJob) { Youtube::Publisher.new(feed.reload).publish! }
      end
    end

    it "leaves out what is not ready to publish" do
      create(:hls_video_episode, podcast: podcast, published_at: nil)
      create(:hls_video_episode, podcast: podcast, published_at: 2.weeks.ago)
      create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago, uncut_status: "processing")
      create(:episode_with_media, podcast: podcast, published_at: 1.day.ago)
      create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago).tap { |other| other.update!(feeds: []) }

      assert_empty publisher.publish!
      assert_no_enqueued_jobs only: Youtube::UploadVideoJob
    end

    it "adopts videos an earlier connection uploaded to the channel" do
      video = create_video(feed: nil, credential: nil, channel_id: "UC1")
      other_channel = create(:youtube_video, video_id: "elsewhere", status: "published")

      assert_equal [video], publisher.publish!

      assert_equal feed, video.reload.feed
      assert_equal credential, video.credential
      assert_equal 1, Youtube::Video.where(episode: episode).count
      refute_equal feed, other_channel.reload.feed
    end

    it "tries a video again once what failed its checks is fixed" do
      video = create_video(video_id: nil, status: "failed", failure_reason: "invalidMetadata", last_error: "Too long")
      episode.update_column(:title, "a" * 101)

      publisher.publish!
      assert_equal :failed, status(video)

      episode.update_column(:title, "Short enough")
      Youtube::Publisher.new(feed.reload).publish!

      assert_equal :pending, status(video)
      assert_nil video.last_error
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
    end

    it "tries a video that was too long again once the channel is verified" do
      credential.update!(long_uploads_status: "eligible")
      video = create_video(video_id: nil, status: "failed", failure_reason: "tooLong")

      publisher.publish!
      assert_equal :failed, status(video)
      assert_no_enqueued_jobs only: Youtube::UploadVideoJob

      # the daily recheck reads the channel's limits again
      credential.update!(long_uploads_status: "allowed")
      Youtube::Publisher.new(feed.reload).publish!

      assert_equal :pending, status(video)
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
      assert_no_api_calls
    end

    it "starts over when the episode of a failed upload has a new file" do
      video = create_video(video_id: nil, status: "failed", failure_reason: "invalidFile", source_url: "http://some/older-file.mp4")

      videos = publisher.publish!

      assert_nil Youtube::Video.find_by(id: video.id)
      assert_equal 1, videos.size
      assert_equal :pending, status(videos.first)
      assert_equal episode.uncut, videos.first.source
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: videos)
    end

    it "leaves other failures until they are retried by hand" do
      video = create_video(video_id: nil, status: "failed", failure_reason: "invalidCategoryId")

      publisher.publish!

      assert_equal :failed, status(video)
      assert_empty unfinished
      assert_no_enqueued_jobs only: Youtube::UploadVideoJob
    end

    it "queues uploads again when their job was lost or their wait is over" do
      stalled = create_video(video_id: nil, status: "uploading")
      waited = create_video(create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago), video_id: nil, status: "pending", retry_after: 1.minute.ago)
      waiting = create_video(create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago), video_id: nil, status: "pending", retry_after: 1.hour.from_now)
      fresh = create_video(create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago), video_id: nil, status: "pending")
      Youtube::Video.where(id: [stalled, waited, waiting]).update_all(updated_at: 10.minutes.ago)

      publisher.publish!

      queued = enqueued_jobs.select { |job| job["job_class"] == "Youtube::UploadVideoJob" }.map { |job| GlobalID.parse(job["arguments"].first["_aj_globalid"]).model_id.to_i }
      assert_equal [stalled.id, waited.id].sort, queued.sort
      refute_includes queued, fresh.id
    end

    it "queues an upload again once its job has stopped beating" do
      dead = create_video(video_id: nil, status: "uploading")
      owned = create_video(create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago), video_id: nil, status: "uploading")
      stale = Youtube::Video::HEARTBEAT_STALE_AFTER.ago - 1.minute
      dead.update_columns(job_id: "job-1", heartbeat_at: stale, updated_at: stale)
      owned.update_columns(job_id: "job-2", heartbeat_at: 3.minutes.ago, updated_at: 3.minutes.ago)

      publisher.publish!

      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [dead])
      assert_enqueued_jobs 1, only: Youtube::UploadVideoJob
    end
  end

  describe "processing" do
    it "publishes a video once youtube has processed it" do
      video = create_video(status: "processing")
      list = stub_list(resource(video))

      publisher.publish!

      assert_requested list, times: 1
      assert_not_requested :put, videos_url, query: hash_including({})
      assert_equal :published, status(video)
      assert_equal "processed", facade(video).upload_status
      assert_in_delta Time.current, video.published_at, 5.seconds
      assert_in_delta Time.current, facade(video).checked_at, 5.seconds
      assert_equal "Old Title", facade(video).remote.dig("snippet", "title")
      assert facade(video).delivery_status.delivered?
    end

    it "waits while youtube is still processing" do
      video = create_video(status: "processing")
      stub_list(resource(video, upload_status: "uploaded"))

      publisher.publish!

      assert_equal :processing, status(video)
      assert_equal 1, facade(video).delivery_status.asset_processing_attempts
      refute facade(video).delivery_status.delivered?
    end

    it "asks about every processing video in one call" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      first = create_video(status: "processing")
      second = create_video(other, status: "processing")
      list = stub_request(:get, videos_url).with(query: hash_including(id: "#{first.video_id},#{second.video_id}"))
        .to_return(status: 200, body: {items: [resource(first), resource(second)]}.to_json, headers: json)

      publisher.publish!

      assert_requested list, times: 1
      assert_equal :published, status(first)
      assert_equal :published, status(second)
    end

    it "records a video youtube failed to process or rejected" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      failed = create_video(status: "processing")
      rejected = create_video(other, status: "processing")
      stub_list(
        resource(failed, upload_status: "failed").deep_merge(status: {failureReason: "codec"}),
        resource(rejected, upload_status: "rejected").deep_merge(status: {rejectionReason: "duplicate"})
      )

      publisher.publish!

      assert_equal :failed, status(failed)
      assert_equal "codec", facade(failed).failure_reason
      assert_equal :rejected, status(rejected)
      assert_equal "duplicate", facade(rejected).rejection_reason
      assert_empty unfinished
    end

    it "records a video that is gone from youtube" do
      video = create_video(status: "processing", uploaded_at: 1.hour.ago)
      stub_list

      publisher.publish!

      assert_equal :missing, status(video)
      assert_empty unfinished
    end

    it "gives youtube time to list a video it was just sent" do
      video = create_video(status: "processing", uploaded_at: 1.minute.ago)
      stub_list

      publisher.publish!

      assert_equal :processing, status(video)
    end
  end

  describe "going live" do
    it "makes a video uploaded ahead of its release visible" do
      video = create_video(status: "ready", privacy_status: "private")
      list = stub_list(resource(video))
      update = stub_update(part: "status") do |req|
        body = JSON.parse(req.body)
        body["id"] == video.video_id &&
          body["status"] == {"embeddable" => true, "license" => "youtube", "publicStatsViewable" => true,
                             "privacyStatus" => "public", "selfDeclaredMadeForKids" => false, "containsSyntheticMedia" => false} &&
          !body.key?("snippet")
      end

      publisher.publish!

      assert_requested list
      assert_requested update
      assert_equal :published, status(video)
      assert_equal "public", facade(video).privacy_status
    end

    it "makes it as visible as was chosen for the episode" do
      episode.create_youtube_config!(privacy_status: "unlisted")
      video = create_video(status: "ready", privacy_status: "private")
      stub_list(resource(video))
      update = stub_update(part: "status") { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "unlisted" }

      publisher.publish!

      assert_requested update
      assert_equal :published, status(video)
      assert_equal "unlisted", facade(video).privacy_status
    end

    it "keeps a scheduled episode's video private" do
      episode.update_column(:published_at, 1.day.from_now)
      video = create_video(status: "ready", privacy_status: "private")

      publisher.publish!

      assert_no_api_calls
      assert_equal :ready, status(video)
    end

    it "waits out the feed's episode offset" do
      feed.update_column(:episode_offset_seconds, 2.days.to_i)
      video = create_video(status: "ready", privacy_status: "private")

      publisher.publish!

      assert_no_api_calls
      assert_equal :ready, status(video)
    end

    it "adds the video to the feed's playlist" do
      binding.update_columns(playlist_id: "PL1", playlist_title: "The Show")
      video = create_video(status: "ready")
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"}) { |req|
        JSON.parse(req.body) == {"snippet" => {"playlistId" => "PL1", "resourceId" => {"kind" => "youtube#video", "videoId" => video.video_id}}}
      }.to_return(status: 200, body: {id: "item-1"}.to_json, headers: json)

      publisher.publish!

      assert_requested insert
      assert_equal :published, status(video)
      assert_equal "item-1", video.playlist_item_id
      assert_equal "PL1", video.playlist_id

      Youtube::Publisher.new(feed.reload).publish!
      assert_requested insert, times: 1
    end

    it "finds a video that is already in the playlist" do
      binding.update_columns(playlist_id: "PL1")
      video = create_video(status: "ready")
      stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 409, body: {error: {message: "Already there", errors: [{reason: "videoAlreadyInPlaylist"}]}}.to_json, headers: json)
      stub_request(:get, playlist_items_url).with(query: {part: "id", playlistId: "PL1", videoId: video.video_id, maxResults: "1"})
        .to_return(status: 200, body: {items: [{id: "item-9"}]}.to_json, headers: json)

      publisher.publish!

      assert_equal :published, status(video)
      assert_equal "item-9", video.playlist_item_id
    end

    it "tries again later when the playlist cannot be changed" do
      binding.update_columns(playlist_id: "PL1")
      video = create_video(status: "ready")
      stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 404, body: {error: {message: "No playlist", errors: [{reason: "playlistNotFound"}]}}.to_json, headers: json)

      publisher.publish!

      assert_equal :published, status(video)
      assert video.waiting?
      assert_equal "playlistNotFound: No playlist", video.last_error
      assert_nil video.playlist_item_id
    end

    it "adds the video to the playlist chosen for the episode" do
      binding.update_columns(playlist_id: "PL1")
      episode.create_youtube_config!(playlist_ids: {"UC1" => "PL2"})
      video = create_video
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"}) { |req|
        JSON.parse(req.body).dig("snippet", "playlistId") == "PL2"
      }.to_return(status: 200, body: {id: "item-2"}.to_json, headers: json)

      publisher.publish!

      assert_requested insert
      assert_equal "item-2", video.reload.playlist_item_id
      assert_equal "PL2", video.playlist_id
    end

    it "moves a video when another playlist is chosen for its episode" do
      binding.update_columns(playlist_id: "PL1")
      video = create_video(playlist_item_id: "item-1", playlist_id: "PL1")
      episode.create_youtube_config!(playlist_ids: {"UC1" => "PL2"})
      removal = stub_request(:delete, playlist_items_url).with(query: {id: "item-1"}).to_return(status: 204, body: "", headers: json)
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"}) { |req|
        JSON.parse(req.body).dig("snippet", "playlistId") == "PL2"
      }.to_return(status: 200, body: {id: "item-2"}.to_json, headers: json)

      publisher.publish!

      assert_requested removal
      assert_requested insert
      assert_equal "item-2", video.reload.playlist_item_id
      assert_equal "PL2", video.playlist_id

      Youtube::Publisher.new(feed.reload).publish!
      assert_requested insert, times: 1
    end

    it "adds a published video to a playlist chosen later" do
      video = create_video
      binding.update_columns(playlist_id: "PL1")
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 200, body: {id: "item-2"}.to_json, headers: json)

      publisher.publish!

      assert_requested insert
      assert_equal "item-2", video.reload.playlist_item_id
    end
  end

  describe "keeping details current" do
    it "updates a video when its episode changes" do
      video = create_video
      episode.update!(title: "A New Title")
      list = stub_list(resource(video))
      update = stub_update(part: "snippet,status,paidProductPlacementDetails") do |req|
        body = JSON.parse(req.body)
        body["snippet"]["title"] == "A New Title" &&
          body["snippet"]["categoryId"] == "22" &&
          body["snippet"]["defaultLanguage"] == "en" &&
          body["status"]["privacyStatus"] == "public" &&
          body["status"]["embeddable"] == true &&
          body["paidProductPlacementDetails"] == {"hasPaidProductPlacement" => false}
      end

      publisher.publish!

      assert_requested list
      assert_requested update
      assert_equal digest(episode.reload), video.reload.metadata_digest
      assert_equal :published, status(video)

      Youtube::Publisher.new(feed.reload).publish!
      assert_requested update, times: 1
    end

    it "leaves a video that has not changed alone" do
      create_video

      publisher.publish!

      assert_no_api_calls
    end

    it "keeps the privacy a live video was given on youtube" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list(resource(video, privacy: "unlisted"))
      update = stub_update { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "unlisted" }

      publisher.publish!

      assert_requested update
      assert_equal "unlisted", facade(video).privacy_status
    end

    it "does not send details that youtube would refuse" do
      video = create_video
      episode.update_column(:title, "a" * 101)

      publisher.publish!

      assert_no_api_calls
      assert_equal :published, status(video)
      refute_equal digest(episode.reload), video.metadata_digest
    end

    it "does not update a video youtube has since rejected" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list(resource(video, upload_status: "rejected").deep_merge(status: {rejectionReason: "copyright"}))

      publisher.publish!

      assert_not_requested :put, videos_url, query: hash_including({})
      assert_equal :rejected, status(video)
      assert_equal "copyright", facade(video).rejection_reason
    end
  end

  describe "thumbnails" do
    let(:thumbnails_url) { "https://youtube.googleapis.com/upload/youtube/v3/thumbnails/set" }
    let(:session_url) { "https://youtube.googleapis.com/upload/session-1" }
    let(:s3) { Aws::S3::Client.new(stub_responses: true) }
    let(:thumbnail) { create(:episode_preview_image, episode: episode) }
    let(:wanted) { episode.reload.ready_preview_image.digest }

    before do
      s3.stub_responses(:get_object, body: "the image")
      thumbnail
    end

    def publish!
      run = Youtube::Publisher.new(feed.reload)
      ApplicationJob.stub(:s3_client, s3) { run.publish! }
      run
    end

    def stub_thumbnail(video, content_type: "image/png")
      start = stub_request(:post, thumbnails_url).with(query: {videoId: video.video_id})
        .to_return(status: 200, headers: {"X-Goog-Upload-Status" => "active", "X-Goog-Upload-URL" => session_url})
      stub_request(:post, session_url).with(body: "the image", headers: {"Content-Type" => content_type})
        .to_return(status: 200, body: {items: [{}]}.to_json, headers: json.merge("X-Goog-Upload-Status" => "final"))
      start
    end

    def stub_refusal(video, status, reason)
      body = {error: {message: "Refused", errors: [{reason: reason}]}}
      stub_request(:post, thumbnails_url).with(query: {videoId: video.video_id}).to_return(status: status, body: body.to_json, headers: json)
    end

    it "sets the episode's thumbnail on its video, once" do
      video = create_video
      set = stub_thumbnail(video)

      run = publish!

      assert_requested set
      assert_requested :post, session_url
      assert_equal wanted, video.reload.thumbnail_digest
      assert_nil video.thumbnail_error
      assert_empty unfinished(run)
      assert_equal [{bucket: ENV["FEEDER_STORAGE_BUCKET"], key: thumbnail.path}], s3.api_requests.map { |req| req[:params] }

      publish!
      assert_requested set, times: 1
    end

    it "sets the thumbnail on a video uploaded ahead of its release" do
      episode.update_column(:published_at, 1.day.from_now)
      video = create_video(status: "ready", privacy_status: "private")
      set = stub_thumbnail(video)

      publish!

      assert_requested set
      assert_not_requested :put, videos_url, query: hash_including({})
      assert_equal :ready, status(video)
    end

    it "sets the thumbnail as a video goes live" do
      video = create_video(status: "ready", privacy_status: "private")
      set = stub_thumbnail(video)
      stub_list(resource(video))
      stub_update(part: "status")

      publish!

      assert_requested set
      assert_equal wanted, video.reload.thumbnail_digest
      assert_equal :published, status(video)
    end

    it "sets a thumbnail that replaces the last" do
      video = create_video(thumbnail_digest: wanted)
      create(:episode_preview_image, episode: episode, original_url: "test/fixtures/other.png", format: "jpeg")
      set = stub_thumbnail(video, content_type: "image/jpeg")

      publish!

      assert_requested set
      refute_equal wanted, video.reload.thumbnail_digest
    end

    it "does not set the episode's cover image" do
      thumbnail.destroy
      create(:episode_image, episode: episode, format: "jpeg")
      video = create_video

      run = publish!

      assert_not_requested :post, thumbnails_url, query: hash_including({})
      assert_empty unfinished(run)
      assert_nil video.reload.thumbnail_digest
    end

    it "sets nothing until there is an image to set" do
      thumbnail.update!(status: "processing")
      video = create_video

      run = publish!

      assert_not_requested :post, thumbnails_url, query: hash_including({})
      assert_empty unfinished(run)
      assert_nil video.reload.thumbnail_digest
    end

    it "leaves the thumbnail on youtube when none is wanted any more" do
      video = create_video(thumbnail_digest: wanted)
      thumbnail.destroy

      run = publish!

      assert_not_requested :post, thumbnails_url, query: hash_including({})
      assert_empty unfinished(run)
      assert video.reload.thumbnail_digest.present?
    end

    it "records an image youtube refuses, and still makes the video live" do
      video = create_video(status: "ready", privacy_status: "private")
      refused = stub_refusal(video, 403, "forbidden")
      stub_list(resource(video))
      stub_update(part: "status")

      run = publish!

      assert_equal :published, status(video)
      assert_equal wanted, video.reload.thumbnail_digest
      assert_match(/verified with YouTube/, video.thumbnail_error)
      assert_nil video.last_error
      refute video.waiting?
      assert_empty unfinished(run)

      publish!
      assert_requested refused, times: 1
    end

    it "tries an image youtube refused again once it is changed" do
      video = create_video(thumbnail_digest: wanted, thumbnail_error: "YouTube could not use this image as a thumbnail.")
      create(:episode_preview_image, episode: episode, original_url: "test/fixtures/other.png")
      set = stub_thumbnail(video)

      publish!

      assert_requested set
      assert_nil video.reload.thumbnail_error
    end

    it "does not hold a video back for a thumbnail youtube cannot take just now" do
      video = create_video(status: "ready", privacy_status: "private")
      failed = stub_refusal(video, 500, "backendError")
      stub_list(resource(video))
      stub_update(part: "status")

      run = publish!

      assert_requested failed
      assert_equal :published, status(video)
      assert_nil video.reload.thumbnail_digest
      assert_nil video.thumbnail_error
      assert_equal [episode], unfinished(run)
    end

    it "tries a thumbnail again later, waiting longer each time" do
      video = create_video
      limited = stub_refusal(video, 429, "uploadRateLimitExceeded")

      run = publish!

      assert video.reload.waiting?
      assert_match(/uploadRateLimitExceeded/, video.last_error)
      assert_equal [episode], unfinished(run)

      publish!
      assert_requested limited, times: 1

      video.update!(retry_after: 1.minute.ago)
      publish!
      assert_requested limited, times: 2
      assert_equal 2, video.reload.error_count
    end

    it "records an image that is gone from storage" do
      s3.stub_responses(:get_object, "NoSuchKey")
      video = create_video

      run = publish!

      assert_equal "The image file could not be found.", video.reload.thumbnail_error
      assert_equal wanted, video.thumbnail_digest
      assert_empty unfinished(run)
      assert_not_requested :post, thumbnails_url, query: hash_including({})
    end

    it "tries again later when the image cannot be read, and carries on" do
      s3.stub_responses(:get_object, "ServiceUnavailable")
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      video = create_video
      fine = create_video(other, status: "ready")

      run = publish!

      assert video.reload.waiting?
      assert_nil video.thumbnail_digest
      assert_equal [episode], unfinished(run)
      assert_equal :published, status(fine)
    end

    it "waits for the quota before setting a thumbnail" do
      video = create_video

      with_cache do
        Youtube::Quota.exhaust!(:queries)

        run = publish!

        assert_not_requested :post, thumbnails_url, query: hash_including({})
        assert_equal Youtube::Quota.exhausted_until(:queries).to_i, video.reload.retry_after.to_i
        assert_equal [episode], unfinished(run)
      end
    end

    it "records a video that is gone when its thumbnail is set" do
      video = create_video
      stub_refusal(video, 404, "videoNotFound")

      publish!

      assert_equal :missing, status(video)
    end
  end

  describe "episodes that leave the feed" do
    let(:video) { create_video }

    def assert_archived
      list = stub_list(resource(video))
      update = stub_update(part: "status") { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "private" }

      publisher.publish!

      assert_requested list
      assert_requested update
      assert_equal :archived, status(video)
      assert_equal "private", facade(video).privacy_status
      assert_in_delta Time.current, video.archived_at, 5.seconds
    end

    it "makes the video of an unpublished episode private" do
      video
      episode.update_column(:published_at, nil)

      assert_archived
    end

    it "makes the video of a deleted episode private" do
      video
      episode.update_column(:deleted_at, Time.current)

      assert_archived
    end

    it "makes the video of an episode removed from the feed private" do
      video
      episode.update!(feeds: [])

      assert_archived
    end

    it "archives a video uploaded ahead of a release that was called off" do
      video = create_video(status: "ready", privacy_status: "private")
      episode.update_column(:published_at, nil)

      publisher.publish!

      assert_no_api_calls
      assert_equal :archived, status(video)
    end

    it "leaves the video as it is when the feed says so" do
      config.update!(on_unpublish: "leave")
      video
      episode.update_column(:published_at, nil)

      publisher.publish!

      assert_no_api_calls
      assert_equal :published, status(video)
    end

    it "does not archive episodes beyond the feed's displayed count" do
      feed.update_column(:display_episodes_count, 1)
      older = create(:hls_video_episode, podcast: podcast, published_at: 3.days.ago)
      old_video = create_video(older)
      video

      publisher.publish!

      assert_no_api_calls
      assert_equal :published, status(old_video)
      assert_equal :published, status(video)
    end

    it "makes the video visible again when its episode returns" do
      video = create_video(status: "archived", privacy_status: "private", archived_at: 1.day.ago)
      stub_list(resource(video))
      update = stub_update(part: "status") { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "public" }

      publisher.publish!

      assert_requested update
      assert_equal :published, status(video)
      assert_nil video.archived_at
    end
  end

  describe "when something goes wrong" do
    it "records a video that is gone when it is updated" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list

      publisher.publish!

      assert_equal :missing, status(video)
    end

    it "carries on with the other videos" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      broken = create_video(status: "ready", privacy_status: "private")
      fine = create_video(other, status: "ready")
      stub_list(resource(broken))
      stub_update(status: 500, reason: "backendError")

      publisher.publish!

      assert_equal :ready, status(broken)
      assert broken.waiting?
      assert_match(/backendError/, broken.last_error)
      assert_equal :published, status(fine)
    end

    it "stops for the day when the quota is used up" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      first = create_video(status: "ready", privacy_status: "private")
      second = create_video(other, status: "ready", privacy_status: "private")
      list = stub_list(resource(first))
      stub_update(status: 403, reason: "quotaExceeded")

      with_cache do
        publisher.publish!

        assert Youtube::Quota.exhausted?(:queries)
        refute Youtube::Quota.exhausted?(:uploads)
        assert_equal Youtube::Quota.exhausted_until(:queries).to_i, first.reload.retry_after.to_i
        assert_equal :ready, status(second)
        assert_requested list, times: 1

        Youtube::Publisher.new(feed.reload).publish!
        assert_requested list, times: 1
      end
    end

    it "still queues uploads while the quota for other calls is used up" do
      episode

      with_cache do
        Youtube::Quota.exhaust!(:queries)

        publisher.publish!
      end

      assert_enqueued_with(job: Youtube::UploadVideoJob)
    end

    it "does not raise when the credential needs reconnecting" do
      video = create_video(status: "processing")
      credential.update!(access_token_expires_at: 1.minute.ago)
      stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 400, body: {error: "invalid_grant"}.to_json)

      assert_equal [video], publisher.publish!

      assert credential.reload.revoked?
      assert_equal :processing, status(video)
    end

    it "tries again later when google cannot be reached for a token" do
      video = create_video
      episode.update!(title: "A New Title")
      credential.update!(access_token_expires_at: 1.minute.ago)
      token = stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 503, body: "")

      publisher.publish!

      assert_requested token, times: 1
      assert credential.reload.active?
      assert_equal :published, status(video)
      assert video.waiting?
    end

    it "does not raise when the processing check fails" do
      video = create_video(status: "processing")
      stub_list(status: 500, body: "{}")

      publisher.publish!

      assert_equal :processing, status(video)
    end
  end

  describe "when an episode's file is replaced" do
    let(:old) { create_video(playlist_item_id: "item-1", source_url: "http://some/older-file.mp4") }

    def stub_old(privacy: "public")
      stub_request(:get, videos_url).with(query: hash_including(id: old.video_id))
        .to_return(status: 200, body: {items: [resource(old, privacy: privacy)]}.to_json, headers: json)
    end

    def stub_playlist_removal(status: 204, reason: nil)
      body = reason ? {error: {message: "Gone", errors: [{reason: reason}]}}.to_json : ""
      stub_request(:delete, playlist_items_url).with(query: {id: "item-1"}).to_return(status: status, body: body, headers: json)
    end

    it "leaves the video alone unless the feed says to replace it" do
      old

      assert_equal [old], publisher.publish!

      assert_nil old.reload.superseded_at
      assert_no_enqueued_jobs only: Youtube::UploadVideoJob
      assert_no_api_calls
    end

    it "uploads the new file when the feed says to" do
      config.update!(on_media_change: "replace")
      old

      videos = publisher.publish!

      replacement = episode.youtube_video("UC1")
      assert_equal [replacement], videos
      refute_equal old, replacement
      assert_equal :pending, status(replacement)
      assert_equal episode.uncut, replacement.source
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [replacement])
      assert_in_delta Time.current, old.reload.superseded_at, 5.seconds
      assert_nil old.archived_at
      assert_equal [episode], unfinished
      assert_no_api_calls
    end

    it "waits for the new file to be ready" do
      config.update!(on_media_change: "replace")
      old
      episode.uncut.update_column(:status, "processing")

      publisher.publish!

      assert_nil old.reload.superseded_at
    end

    it "does not replace the video of an episode that left the feed" do
      config.update!(on_media_change: "replace", on_unpublish: "leave")
      old
      episode.update_column(:published_at, nil)

      publisher.publish!

      assert_nil old.reload.superseded_at
    end

    it "replaces a video youtube failed or rejected, whatever the feed says" do
      old = create_video(status: "rejected", rejection_reason: "duplicate", source_url: "http://some/older-file.mp4")

      publisher.publish!

      assert old.reload.superseded_at
      assert old.archived_at
      assert_equal :pending, status(episode.youtube_video("UC1"))
    end

    it "replaces a video when asked" do
      replacement = replace!(old)

      assert_equal :pending, status(replacement)
      assert_equal replacement, episode.youtube_video("UC1")
      assert old.reload.superseded_at
      assert_equal episode.uncut.url, facade(replacement).delivery_status.source_url
      refute facade(replacement).delivery_status.uploaded?
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [replacement])
    end

    it "starts a failed upload over when asked" do
      failed = create_video(video_id: nil, status: "failed", failure_reason: "sourceMissing")

      replacement = replace!(failed)

      assert_equal :pending, status(replacement)
      assert_nil Youtube::Video.find_by(id: failed.id)
    end

    it "replaces nothing without a file" do
      old
      episode.uncut.update_column(:status, "processing")

      assert_nil replace!(old)
      assert_nil old.reload.superseded_at
    end

    it "keeps the old video up while the new one is on its way" do
      binding.update_columns(playlist_id: "PL1")
      old
      replace!(old)

      Youtube::Publisher.new(feed.reload).publish!

      assert_no_api_calls
      assert_nil old.reload.archived_at
      assert_equal "item-1", old.playlist_item_id
    end

    it "makes the old video private once the new one is live" do
      binding.update_columns(playlist_id: "PL1")
      old
      replacement = replace!(old)
      finish_upload(replacement, "new-vid")
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 200, body: {id: "item-2"}.to_json, headers: json)
      list = stub_old
      update = stub_update(part: "status") do |req|
        body = JSON.parse(req.body)
        body["id"] == old.video_id && body.dig("status", "privacyStatus") == "private"
      end
      removal = stub_playlist_removal

      run = Youtube::Publisher.new(feed.reload)
      run.publish!

      assert_equal :published, status(replacement)
      assert_equal "item-2", replacement.playlist_item_id
      assert_requested insert
      assert_requested list
      assert_requested update
      assert_requested removal
      assert_nil old.reload.playlist_item_id
      assert_in_delta Time.current, old.archived_at, 5.seconds
      assert_empty unfinished(run)
      assert facade(replacement).delivery_status.delivered?

      Youtube::Publisher.new(feed.reload).publish!
      assert_requested update, times: 1
    end

    it "does not mind when the old video already left the playlist" do
      old
      finish_upload(replace!(old), "new-vid", published: true)
      stub_old(privacy: "private")
      stub_playlist_removal(status: 404, reason: "playlistItemNotFound")

      Youtube::Publisher.new(feed.reload).publish!

      assert old.reload.archived_at
      assert_nil old.playlist_item_id
      assert_not_requested :put, videos_url, query: hash_including({})
    end

    it "tries again later when the old video cannot be made private" do
      old
      finish_upload(replace!(old), "new-vid", published: true)
      stub_old
      stub_update(status: 500, reason: "backendError")

      run = Youtube::Publisher.new(feed.reload)
      run.publish!

      assert_nil old.reload.archived_at
      assert old.waiting?
      assert_equal [episode], unfinished(run)
      refute facade(episode.youtube_video("UC1")).delivery_status.delivered?
    end

    it "takes down a replaced video that is gone from youtube without a call to change it" do
      old
      finish_upload(replace!(old), "new-vid", published: true)
      stub_request(:get, videos_url).with(query: hash_including(id: old.video_id))
        .to_return(status: 200, body: {items: []}.to_json, headers: json)
      stub_playlist_removal

      run = Youtube::Publisher.new(feed.reload)
      run.publish!

      assert_not_requested :put, videos_url, query: hash_including({})
      assert old.reload.archived_at
      assert_empty unfinished(run)
    end

    it "makes a replaced video private when its episode leaves the feed" do
      old
      replacement = replace!(old)
      episode.update_column(:published_at, nil)
      stub_old
      update = stub_update(part: "status")
      stub_playlist_removal

      Youtube::Publisher.new(feed.reload).publish!

      assert_requested update
      assert old.reload.archived_at
      assert_equal :pending, status(replacement)
    end
  end

  describe "when the quota is used up" do
    it "comes back to a video after the quota resets" do
      video = create_video
      episode.update!(title: "A New Title")

      with_cache do
        resets = Youtube::Quota.exhaust!(:queries)

        publisher.publish!

        assert_no_api_calls
        assert_equal resets.to_i, video.reload.retry_after.to_i
        assert_equal [episode], unfinished
      end
    end
  end

  describe "#mark_deliveries!" do
    it "marks what each episode's video still needs, without asking youtube" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      due = create(:hls_video_episode, podcast: podcast, published_at: 1.day.from_now)
      live = create_video
      waiting = create_video(other, status: "ready", privacy_status: "private")

      marked = publisher.mark_deliveries!

      assert_equal [other, due], marked.map(&:feeder_episode)
      assert facade(live).delivery_status.delivered?
      refute facade(waiting).delivery_status.delivered?
      assert facade(waiting).delivery_status.uploaded?
      refute Youtube::EpisodeDeliveryStatus.current(due, channel_id: "UC1").uploaded?
      assert_nil due.youtube_video("UC1")
      assert_no_enqueued_jobs only: Youtube::UploadVideoJob
      assert_no_api_calls
    end

    it "marks a delivered video again when its episode changes" do
      video = create_video
      episode.update!(title: "A New Title")

      assert_equal [episode], publisher.mark_deliveries!.map(&:feeder_episode)
      refute facade(video).delivery_status.delivered?
    end

    it "has nothing for a feed whose videos are all in order" do
      create_video
      create(:hls_video_episode, podcast: podcast, published_at: 1.month.ago)

      assert_no_difference "Integrations::EpisodeDeliveryStatus.count" do
        assert_empty publisher.mark_deliveries!
      end
    end
  end

  describe "#unfinished" do
    it "is empty once every video has arrived" do
      create_video

      publisher.publish!

      assert_empty publisher.unfinished
    end

    it "has the uploads and the videos youtube is still processing" do
      processing = create_video(status: "processing", uploaded_at: 1.hour.ago)
      create(:hls_video_episode, podcast: podcast, published_at: 1.hour.ago)
      stub_list(resource(processing, upload_status: "uploaded"))

      publisher.publish!

      assert_equal %i[processing pending], publisher.unfinished.map(&:status)
    end

    it "has a video with a call to try again" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list(resource(video))
      stub_update(status: 500, reason: "backendError")

      publisher.publish!

      assert_equal [episode], unfinished
      assert video.reload.waiting?
    end

    it "leaves out a video uploaded ahead of its release" do
      episode.update_column(:published_at, 1.day.from_now)
      create_video(status: "ready", privacy_status: "private")

      publisher.publish!

      assert_empty publisher.unfinished
    end

    it "forgets a call that no longer needs making" do
      video = create_video(retry_after: 1.minute.ago, error_count: 2, last_error: "backendError")

      publisher.publish!

      assert_no_api_calls
      assert_nil video.reload.retry_after
      assert_nil video.last_error
      assert_empty publisher.unfinished
    end

    it "makes a call again once its wait is over" do
      video = create_video(retry_after: 1.minute.ago, error_count: 2, last_error: "backendError")
      episode.update!(title: "A New Title")
      stub_list(resource(video))
      update = stub_update

      publisher.publish!

      assert_requested update
      assert_equal 0, video.reload.error_count
      assert_empty publisher.unfinished
    end
  end
end
