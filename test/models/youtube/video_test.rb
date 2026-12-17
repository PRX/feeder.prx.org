require "test_helper"

describe Youtube::Video do
  let(:episode) { create(:hls_video_episode) }
  let(:feed) { episode.podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: episode.podcast.account_id, channel_id: "UC1") }
  let(:video) { create(:youtube_video, episode: episode, credential: credential) }

  describe ".create_for!" do
    it "makes a pending video of the episode's file for the feed's channel" do
      create(:youtube_channel_feed_binding, feed: feed, credential: credential)

      video = Youtube::Video.create_for!(episode, feed)

      assert video.pending?
      assert_equal "UC1", video.channel_id
      assert_equal credential, video.credential
      assert_equal feed, video.feed
      assert_equal episode.uncut.guid, video.source_guid
      assert_equal episode.uncut.id, video.source_media_resource_id
      assert_equal episode.uncut.file_size, video.source_size
      assert_equal "original", video.source_kind
      assert_equal [[1.23, 4.56]], video.source_segmentation
      assert_equal video, episode.youtube_video("UC1")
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

      video.source_guid = "an-older-file"

      assert_nil video.source
    end
  end

  describe "#uploadable?" do
    it "is for videos that have not finished uploading" do
      assert video.uploadable?
      assert Youtube::Video.new(status: "uploading").uploadable?
      refute Youtube::Video.new(status: "processing").uploadable?
      refute Youtube::Video.new(status: "failed").uploadable?
      refute Youtube::Video.new(status: "pending", superseded_at: Time.current).uploadable?
    end
  end

  describe "#unfinished?" do
    it "is for videos on their way to youtube" do
      assert video.unfinished?
      assert Youtube::Video.new(status: "uploading").unfinished?
      assert Youtube::Video.new(status: "processing", uploaded_at: 1.hour.ago).unfinished?
      refute Youtube::Video.new(status: "ready").unfinished?
      refute Youtube::Video.new(status: "published").unfinished?
      refute Youtube::Video.new(status: "failed").unfinished?
      refute Youtube::Video.new(status: "processing", uploaded_at: 1.hour.ago, superseded_at: Time.current).unfinished?
    end

    it "is for videos with a call to try again" do
      assert Youtube::Video.new(status: "published", retry_after: 1.hour.from_now).unfinished?
      assert Youtube::Video.new(status: "published", retry_after: 1.hour.ago, superseded_at: Time.current).unfinished?
    end

    it "goes on however often a call has failed" do
      assert Youtube::Video.new(status: "pending", error_count: 50, retry_after: 1.hour.from_now).unfinished?
      assert Youtube::Video.new(status: "published", error_count: 50, retry_after: 1.hour.from_now).unfinished?
    end

    it "ends when nothing happens for too long" do
      refute Youtube::Video.new(status: "published", retry_after: 2.days.ago).unfinished?
      refute Youtube::Video.new(status: "processing", uploaded_at: 2.days.ago).unfinished?
    end
  end

  describe "the lease" do
    it "is held by one worker at a time" do
      other = Youtube::Video.find(video.id)

      assert video.claim_lease
      refute other.claim_lease
      assert_equal 1, Youtube::Video.leased.count

      video.release_lease

      assert_nil video.lock_token
      assert_equal 0, Youtube::Video.leased.count
      assert other.claim_lease
    end

    it "can be taken once it has expired" do
      other = Youtube::Video.find(video.id)
      assert video.claim_lease

      travel Youtube::Video::LEASE + 1.minute do
        assert other.claim_lease
      end
    end

    it "is kept by reporting progress" do
      assert video.claim_lease

      travel 8.minutes do
        assert video.record_progress(1024)
      end

      travel 12.minutes do
        refute Youtube::Video.find(video.id).claim_lease
      end
      assert_equal 1024, video.reload.bytes_uploaded
    end

    it "tells a worker that lost it to stop" do
      other = Youtube::Video.find(video.id)
      assert video.claim_lease

      travel Youtube::Video::LEASE + 1.minute do
        assert other.claim_lease
        refute video.record_progress(2048)

        video.release_lease
        assert_equal other.lock_token, Youtube::Video.find(video.id).lock_token
      end
      assert_equal 0, video.reload.bytes_uploaded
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
        assert video.pending?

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

      assert video.failed?
      assert_equal "invalidTitle", video.failure_reason
      assert_equal "The title is not valid", video.last_error
      assert_nil video.retry_after
      assert_nil video.upload_session_uri
      refute video.uploadable?
    end
  end

  describe "#record_remote" do
    def resource(status)
      {"id" => "vid1", "snippet" => {"title" => "On YouTube"}, "status" => status}
    end

    it "is ready once youtube has processed it" do
      video.update!(status: "processing", video_id: "vid1", privacy_status: "private")

      video.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "private"))

      assert video.ready?
      assert_equal "processed", video.upload_status
      assert_equal "On YouTube", video.api_response.dig("snippet", "title")
      assert_in_delta Time.current, video.last_checked_at, 5.seconds
    end

    it "keeps its place when it is only looked at again" do
      video.update!(status: "published", video_id: "vid1", privacy_status: "public")

      video.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "unlisted"))

      assert video.published?
      assert_equal "unlisted", video.privacy_status
    end

    it "records why youtube failed or rejected it" do
      video.update!(status: "processing", video_id: "vid1", retry_after: 1.hour.from_now)

      video.record_remote(resource("uploadStatus" => "failed", "failureReason" => "codec"))
      assert video.failed?
      assert_equal "codec", video.failure_reason
      assert_nil video.retry_after

      video.record_remote(resource("uploadStatus" => "rejected", "rejectionReason" => "duplicate"))
      assert video.rejected?
      assert_equal "duplicate", video.rejection_reason
    end

    it "is missing when youtube no longer has it" do
      video.update!(status: "published", video_id: "vid1", privacy_status: "public", api_response: {"id" => "vid1"})

      video.record_remote(nil)

      assert video.missing?
      assert_nil video.api_response
      assert_equal "public", video.privacy_status

      video.update!(status: "published")
      video.record_remote(resource("uploadStatus" => "deleted"))
      assert video.missing?
    end

    it "is found again when youtube returns it" do
      video.update!(status: "missing", video_id: "vid1")

      video.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "private"))

      assert video.ready?
    end
  end

  it "is outdated once the episode has another file" do
    refute video.outdated?

    video.update!(video_id: "vid1")
    refute video.outdated?

    video.update!(source_guid: "an-older-file")
    assert video.outdated?
  end

  it "reports how much has been uploaded" do
    video.update!(source_size: 3000, bytes_uploaded: 1000)
    assert_equal 33, video.progress

    video.update!(bytes_uploaded: 3000)
    assert_equal 100, video.progress

    video.update!(source_size: nil)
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
      video.update!(source_guid: "an-older-file", source_segmentation: [[nil, 30], [30, nil]])

      assert_equal [30], video.ad_breaks
      assert_empty video.removed_sections
    end

    it "has none for a file without segments" do
      video.update!(source_guid: "an-older-file", source_segmentation: nil)

      assert_empty video.ad_breaks
      assert_empty video.removed_sections
    end
  end

  it "knows when a worker holds its lease" do
    refute video.leased?

    video.update!(locked_until: 1.minute.from_now)
    assert video.leased?

    video.update!(locked_until: 1.minute.ago)
    refute video.leased?
  end
end
