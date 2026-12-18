require "test_helper"

describe Youtube::Video do
  let(:episode) { create(:hls_video_episode) }
  let(:feed) { episode.podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: episode.podcast.account_id, channel_id: "UC1") }
  let(:video) { create(:youtube_video, episode: episode, credential: credential) }

  # the episode's delivery status is of a file it no longer has
  def replace_file(video)
    video.youtube_episode.update_delivery_status(source_url: "http://some/older-file.mp4")
  end

  describe ".create_for!" do
    it "makes an upload of the episode's file for the feed's channel" do
      create(:youtube_channel_feed_binding, feed: feed, credential: credential)

      video = Youtube::Video.create_for!(episode, feed)

      assert video.uploadable?
      assert_equal "UC1", video.channel_id
      assert_equal credential, video.credential
      assert_equal feed, video.feed
      assert_equal episode.uncut, video.source
      assert_equal "original", video.source_kind
      assert_equal [[1.23, 4.56]], video.source_segmentation
      assert_equal video, episode.youtube_video("UC1")
    end

    it "notes the file on the episode's delivery status" do
      create(:youtube_channel_feed_binding, feed: feed, credential: credential)

      Youtube::Video.create_for!(episode, feed)

      status = Youtube::EpisodeDeliveryStatus.current(episode, channel_id: "UC1")
      refute status.uploaded?
      refute status.delivered?
      assert_equal episode.uncut.url, status.source_url
      assert_equal episode.uncut.file_name, status.source_filename
      assert_equal episode.uncut.file_size, status.source_size
    end
  end

  it "has one current video for an episode on a channel" do
    video

    assert_raises(ActiveRecord::RecordNotUnique) do
      create(:youtube_video, episode: episode, credential: credential)
    end

    video.update!(superseded_at: Time.current)
    replacement = create(:youtube_video, episode: episode, credential: credential)

    assert_equal replacement, episode.youtube_video("UC1")
    assert_equal 2, episode.youtube_videos.count
  end

  it "encrypts its upload session" do
    video.update!(upload_session_uri: "https://youtube.googleapis.com/upload?upload_id=secret")

    stored = Youtube::Video.connection.select_value("SELECT upload_session_uri FROM youtube_videos WHERE id = #{video.id}")

    refute_includes stored, "secret"
    assert_equal "https://youtube.googleapis.com/upload?upload_id=secret", video.reload.upload_session_uri
  end

  it "links to the video once it has an id" do
    assert_nil video.url

    video.video_id = "abc123"

    assert_equal "https://www.youtube.com/watch?v=abc123", video.url
  end

  it "keeps its row when its credential is removed" do
    stub_request(:post, Youtube::Oauth::REVOKE_URL).to_return(status: 200, body: "{}")
    video

    assert credential.destroy
    assert_nil video.reload.credential_id
  end

  describe "#source" do
    it "is the episode's file while that is still the one it was made from" do
      assert_equal episode.uncut, video.source

      replace_file(video)

      assert_nil video.source
    end

    it "is nothing for a video that was replaced" do
      video.update!(superseded_at: Time.current)

      assert_nil video.source
    end
  end

  describe "#uploadable?" do
    it "is for videos that have not finished uploading" do
      assert video.uploadable?
      assert Youtube::Video.new(upload_session_uri: "https://example.com/session").uploadable?
      refute Youtube::Video.new(video_id: "vid1").uploadable?
      refute Youtube::Video.new(failure_reason: "tooLong").uploadable?
      refute Youtube::Video.new(superseded_at: Time.current).uploadable?
    end
  end

  describe "ownership" do
    let(:stale) { Youtube::Video::HEARTBEAT_STALE_AFTER + 1.minute }

    it "is one job's at a time" do
      other = Youtube::Video.find(video.id)

      assert video.claim("job-1")
      refute other.claim("job-2")
      assert_equal "job-1", video.job_id
      assert_equal 1, Youtube::Video.owned.count

      video.release

      assert_nil video.job_id
      assert_nil video.reload.heartbeat_at
      assert_equal 0, Youtube::Video.owned.count
      assert other.claim("job-2")
    end

    it "is not taken by a second delivery of the job that has it" do
      assert video.claim("job-1")

      refute Youtube::Video.find(video.id).claim("job-1")
    end

    it "can be taken once the heartbeat is stale" do
      other = Youtube::Video.find(video.id)
      assert video.claim("job-1")

      travel stale do
        assert_equal 0, Youtube::Video.owned.count
        assert other.claim("job-2")
      end
    end

    it "is kept by reporting progress" do
      assert video.claim("job-1")

      travel 8.minutes do
        video.record_progress(1024)
      end

      travel 12.minutes do
        refute Youtube::Video.find(video.id).claim("job-2")
      end
      assert_equal 1024, video.reload.bytes_uploaded
    end

    it "tells a job that lost it to stop" do
      other = Youtube::Video.find(video.id)
      assert video.claim("job-1")

      travel stale do
        assert other.claim("job-2")
        assert_raises(Youtube::Video::LostOwnershipError) { video.record_progress(2048) }

        video.release
        assert_equal "job-2", Youtube::Video.find(video.id).job_id
      end
      assert_equal 0, video.reload.bytes_uploaded
    end

    it "tells apart two deliveries of the same job" do
      other = Youtube::Video.find(video.id)
      assert video.claim("job-1")

      travel stale do
        assert other.claim("job-1")
        assert_raises(Youtube::Video::LostOwnershipError) { video.heartbeat! }

        other.heartbeat!
      end
    end

    it "is not a job's that never claimed it" do
      assert_raises(Youtube::Video::LostOwnershipError) { video.heartbeat! }
    end
  end

  describe "#retry_later!" do
    it "waits longer after each failure" do
      freeze_time do
        video.retry_later!("YouTube is down")

        assert_equal "YouTube is down", video.last_error
        assert_equal 1, video.error_count
        assert_equal 2.minutes.from_now, video.retry_after
        assert video.waiting?
        assert video.uploadable?

        video.retry_later!("YouTube is down")
        assert_equal 4.minutes.from_now, video.retry_after

        video.update!(error_count: 20)
        video.retry_later!("YouTube is down")
        assert_equal Youtube::Video::MAX_RETRY_WAIT.from_now, video.retry_after

        video.retry_later!("Channel limit", wait: 1.hour)
        assert_equal 1.hour.from_now, video.retry_after
      end
    end
  end

  describe "#fail!" do
    it "stops with a reason" do
      video.update!(upload_session_uri: "https://example.com/session", retry_after: 1.hour.from_now)

      video.fail!("invalidTitle", "The title is not valid")

      assert_equal :failed, video.youtube_episode.status
      assert_equal "invalidTitle", video.failure_reason
      assert_equal "The title is not valid", video.last_error
      assert_nil video.retry_after
      assert_nil video.upload_session_uri
      refute video.uploadable?
    end
  end

  it "reports how much has been uploaded" do
    video.youtube_episode.update_delivery_status(source_size: 3000)
    video.update!(bytes_uploaded: 1000)
    assert_equal 33, video.progress

    video.update!(bytes_uploaded: 3000)
    assert_equal 100, video.progress

    video.youtube_episode.update_delivery_status(source_size: nil)
    assert_equal 0, video.progress
  end

  describe "breaks and removed sections" do
    it "uses the episode's breaks while the file is the same" do
      episode.uncut.update!(segmentation: [[nil, 10.5], [10.5, 200], [200, nil]])

      assert_equal [10.5, 200], video.reload.ad_breaks
      assert_empty video.removed_sections
    end

    it "finds sections removed from the start, the middle and the end" do
      episode.uncut.update!(segmentation: [[1.23, 100], [130, 200], [200, 250.5]])

      assert_equal [100, 200], video.reload.ad_breaks
      assert_equal [[0, 1.23], [100, 130], [250.5, nil]], video.removed_sections
    end

    it "uses what it was uploaded with once the episode's file changes" do
      replace_file(video)
      video.update!(source_segmentation: [[nil, 30], [30, nil]])

      assert_equal [30], video.ad_breaks
      assert_empty video.removed_sections
    end

    it "has none for a file without segments" do
      replace_file(video)
      video.update!(source_segmentation: nil)

      assert_empty video.ad_breaks
      assert_empty video.removed_sections
    end
  end

  it "knows when a live job owns it" do
    refute video.owned?

    video.update!(heartbeat_at: 1.minute.ago)
    assert video.owned?

    video.update!(heartbeat_at: Youtube::Video::HEARTBEAT_STALE_AFTER.ago - 1.minute)
    refute video.owned?
  end
end
