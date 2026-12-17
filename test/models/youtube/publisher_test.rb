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

  def resource(video, upload_status: "processed", privacy: video.privacy_status)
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
      assert video.pending?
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
      assert video.reload.failed?

      episode.update_column(:title, "Short enough")
      Youtube::Publisher.new(feed.reload).publish!

      assert video.reload.pending?
      assert_nil video.last_error
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
    end

    it "tries a video that was too long again once the channel is verified" do
      credential.update!(long_uploads_status: "eligible")
      video = create_video(video_id: nil, status: "failed", failure_reason: "tooLong")
      channels = stub_request(:get, "https://youtube.googleapis.com/youtube/v3/channels").with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: [{id: "UC1", snippet: {title: "My Channel"}, status: {longUploadsStatus: "eligible"}}]}.to_json, headers: json)

      publisher.publish!
      assert video.reload.failed?
      assert_requested channels, times: 1

      credential.update!(long_uploads_status: "allowed")
      Youtube::Publisher.new(feed.reload).publish!

      assert video.reload.pending?
      assert_requested channels, times: 1
    end

    it "starts over when the episode of a failed upload has a new file" do
      video = create_video(video_id: nil, status: "failed", failure_reason: "invalidFile", source_guid: "an-older-file")

      videos = publisher.publish!

      assert_nil Youtube::Video.find_by(id: video.id)
      assert_equal 1, videos.size
      assert videos.first.pending?
      assert_equal episode.uncut.guid, videos.first.source_guid
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: videos)
    end

    it "leaves other failures until they are retried by hand" do
      video = create_video(video_id: nil, status: "failed", failure_reason: "invalidCategoryId")

      publisher.publish!

      assert video.reload.failed?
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
  end

  describe "processing" do
    it "publishes a video once youtube has processed it" do
      video = create_video(status: "processing")
      list = stub_list(resource(video))

      publisher.publish!

      assert_requested list, times: 1
      assert_not_requested :put, videos_url, query: hash_including({})
      assert video.reload.published?
      assert_equal "processed", video.upload_status
      assert_in_delta Time.current, video.published_at, 5.seconds
      assert_in_delta Time.current, video.last_checked_at, 5.seconds
      assert_equal "Old Title", video.api_response.dig("snippet", "title")
    end

    it "waits while youtube is still processing" do
      video = create_video(status: "processing")
      stub_list(resource(video, upload_status: "uploaded"))

      publisher.publish!

      assert video.reload.processing?
    end

    it "asks about every processing video in one call" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      first = create_video(status: "processing")
      second = create_video(other, status: "processing")
      list = stub_request(:get, videos_url).with(query: hash_including(id: "#{first.video_id},#{second.video_id}"))
        .to_return(status: 200, body: {items: [resource(first), resource(second)]}.to_json, headers: json)

      publisher.publish!

      assert_requested list, times: 1
      assert first.reload.published?
      assert second.reload.published?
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

      assert failed.reload.failed?
      assert_equal "codec", failed.failure_reason
      assert rejected.reload.rejected?
      assert_equal "duplicate", rejected.rejection_reason
    end

    it "records a video that is gone from youtube" do
      video = create_video(status: "processing", uploaded_at: 1.hour.ago)
      stub_list

      publisher.publish!

      assert video.reload.missing?
      assert_nil video.api_response
    end

    it "gives youtube time to list a video it was just sent" do
      video = create_video(status: "processing", uploaded_at: 1.minute.ago)
      stub_list

      publisher.publish!

      assert video.reload.processing?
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
      assert video.reload.published?
      assert_equal "public", video.privacy_status
    end

    it "keeps a scheduled episode's video private" do
      episode.update_column(:published_at, 1.day.from_now)
      video = create_video(status: "ready", privacy_status: "private")

      publisher.publish!

      assert_no_api_calls
      assert video.reload.ready?
    end

    it "waits out the feed's episode offset" do
      feed.update_column(:episode_offset_seconds, 2.days.to_i)
      video = create_video(status: "ready", privacy_status: "private")

      publisher.publish!

      assert_no_api_calls
      assert video.reload.ready?
    end

    it "adds the video to the feed's playlist" do
      binding.update_columns(playlist_id: "PL1", playlist_title: "The Show")
      video = create_video(status: "ready")
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"}) { |req|
        JSON.parse(req.body) == {"snippet" => {"playlistId" => "PL1", "resourceId" => {"kind" => "youtube#video", "videoId" => video.video_id}}}
      }.to_return(status: 200, body: {id: "item-1"}.to_json, headers: json)

      publisher.publish!

      assert_requested insert
      assert video.reload.published?
      assert_equal "item-1", video.playlist_item_id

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

      assert video.reload.published?
      assert_equal "item-9", video.playlist_item_id
    end

    it "tries again later when the playlist cannot be changed" do
      binding.update_columns(playlist_id: "PL1")
      video = create_video(status: "ready")
      stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 404, body: {error: {message: "No playlist", errors: [{reason: "playlistNotFound"}]}}.to_json, headers: json)

      publisher.publish!

      assert video.reload.published?
      assert video.waiting?
      assert_equal "playlistNotFound: No playlist", video.last_error
      assert_nil video.playlist_item_id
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
      assert video.published?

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
      assert_equal "unlisted", video.reload.privacy_status
    end

    it "does not send details that youtube would refuse" do
      video = create_video
      episode.update_column(:title, "a" * 101)

      publisher.publish!

      assert_no_api_calls
      assert video.reload.published?
      refute_equal digest(episode.reload), video.metadata_digest
    end

    it "does not update a video youtube has since rejected" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list(resource(video, upload_status: "rejected").deep_merge(status: {rejectionReason: "copyright"}))

      publisher.publish!

      assert_not_requested :put, videos_url, query: hash_including({})
      assert video.reload.rejected?
      assert_equal "copyright", video.rejection_reason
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
      assert video.reload.archived?
      assert_equal "private", video.privacy_status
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
      video.update!(status: "ready", privacy_status: "private")
      episode.update_column(:published_at, nil)

      publisher.publish!

      assert_no_api_calls
      assert video.reload.archived?
    end

    it "leaves the video as it is when the feed says so" do
      config.update!(on_unpublish: "leave")
      video
      episode.update_column(:published_at, nil)

      publisher.publish!

      assert_no_api_calls
      assert video.reload.published?
    end

    it "does not archive episodes beyond the feed's displayed count" do
      feed.update_column(:display_episodes_count, 1)
      older = create(:hls_video_episode, podcast: podcast, published_at: 3.days.ago)
      old_video = create_video(older)
      video

      publisher.publish!

      assert_no_api_calls
      assert old_video.reload.published?
      assert video.reload.published?
    end

    it "makes the video visible again when its episode returns" do
      video.update!(status: "archived", privacy_status: "private", archived_at: 1.day.ago)
      stub_list(resource(video))
      update = stub_update(part: "status") { |req| JSON.parse(req.body).dig("status", "privacyStatus") == "public" }

      publisher.publish!

      assert_requested update
      assert video.reload.published?
      assert_nil video.archived_at
    end
  end

  describe "when something goes wrong" do
    it "records a video that is gone when it is updated" do
      video = create_video
      episode.update!(title: "A New Title")
      stub_list

      publisher.publish!

      assert video.reload.missing?
    end

    it "carries on with the other videos" do
      other = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      broken = create_video(status: "ready", privacy_status: "private")
      fine = create_video(other, status: "ready")
      stub_list(resource(broken))
      stub_update(status: 500, reason: "backendError")

      publisher.publish!

      assert broken.reload.ready?
      assert broken.waiting?
      assert_match(/backendError/, broken.last_error)
      assert fine.reload.published?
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
        assert second.reload.ready?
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
      assert video.reload.processing?
    end

    it "tries again later when google cannot be reached for a token" do
      video = create_video
      episode.update!(title: "A New Title")
      credential.update!(access_token_expires_at: 1.minute.ago)
      token = stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 503, body: "")

      publisher.publish!

      assert_requested token, times: 1
      assert credential.reload.active?
      assert video.reload.published?
      assert video.waiting?
    end

    it "holds the feed's lock while it works" do
      held = nil
      # called as the publisher
      check = -> {
        sql = "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND classid = 2 AND objid = #{feed.id}"
        held = ActiveRecord::Base.connection.select_value(sql)
      }

      Youtube::Publisher.stub_any_instance(:adopt_videos, check) { publisher.publish! }

      assert_equal 1, held
    end

    it "does not raise when the processing check fails" do
      video = create_video(status: "processing")
      stub_list(status: 500, body: "{}")

      publisher.publish!

      assert video.reload.processing?
    end
  end

  describe "when an episode's file is replaced" do
    let(:old) { create_video(playlist_item_id: "item-1", source_guid: "an-older-file") }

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
      assert replacement.pending?
      assert_equal episode.uncut.guid, replacement.source_guid
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [replacement])
      assert_in_delta Time.current, old.reload.superseded_at, 5.seconds
      assert old.published?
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
      old.update!(status: "rejected", rejection_reason: "duplicate")

      publisher.publish!

      assert old.reload.superseded_at
      assert episode.youtube_video("UC1").pending?
    end

    it "replaces a video when asked" do
      replacement = publisher.replace!(old)

      assert replacement.pending?
      assert_equal replacement, episode.youtube_video("UC1")
      assert old.reload.superseded_at
      assert_enqueued_with(job: Youtube::UploadVideoJob, args: [replacement])
    end

    it "starts a failed upload over when asked" do
      failed = create_video(video_id: nil, status: "failed", failure_reason: "sourceMissing")

      replacement = publisher.replace!(failed)

      assert replacement.pending?
      assert_nil Youtube::Video.find_by(id: failed.id)
    end

    it "replaces nothing without a file" do
      old
      episode.uncut.update_column(:status, "processing")

      assert_nil publisher.replace!(old)
      assert_nil old.reload.superseded_at
    end

    it "keeps the old video up while the new one is on its way" do
      binding.update_columns(playlist_id: "PL1")
      old
      publisher.replace!(old)

      Youtube::Publisher.new(feed.reload).publish!

      assert_no_api_calls
      assert old.reload.published?
      assert_equal "item-1", old.playlist_item_id
    end

    it "makes the old video private once the new one is live" do
      binding.update_columns(playlist_id: "PL1")
      old
      replacement = publisher.replace!(old)
      replacement.update!(status: "ready", video_id: "new-vid", privacy_status: "public", metadata_digest: digest)
      insert = stub_request(:post, playlist_items_url).with(query: {part: "snippet"})
        .to_return(status: 200, body: {id: "item-2"}.to_json, headers: json)
      list = stub_request(:get, videos_url).with(query: hash_including(id: old.video_id))
        .to_return(status: 200, body: {items: [resource(old)]}.to_json, headers: json)
      update = stub_update(part: "status") do |req|
        body = JSON.parse(req.body)
        body["id"] == old.video_id && body.dig("status", "privacyStatus") == "private"
      end
      removal = stub_playlist_removal

      Youtube::Publisher.new(feed.reload).publish!

      assert replacement.reload.published?
      assert_equal "item-2", replacement.playlist_item_id
      assert_requested insert
      assert_requested list
      assert_requested update
      assert_requested removal
      assert old.reload.archived?
      assert_equal "private", old.privacy_status
      assert_nil old.playlist_item_id
      assert_in_delta Time.current, old.archived_at, 5.seconds

      Youtube::Publisher.new(feed.reload).publish!
      assert_requested update, times: 1
    end

    it "does not mind when the old video already left the playlist" do
      old.update!(privacy_status: "private")
      publisher.replace!(old).update!(status: "published", video_id: "new-vid", privacy_status: "public", metadata_digest: digest)
      stub_playlist_removal(status: 404, reason: "playlistItemNotFound")

      Youtube::Publisher.new(feed.reload).publish!

      assert old.reload.archived?
      assert_nil old.playlist_item_id
      assert_not_requested :put, videos_url, query: hash_including({})
    end

    it "tries again later when the old video cannot be made private" do
      old
      publisher.replace!(old).update!(status: "published", video_id: "new-vid", privacy_status: "public", metadata_digest: digest)
      stub_request(:get, videos_url).with(query: hash_including(id: old.video_id))
        .to_return(status: 200, body: {items: [resource(old)]}.to_json, headers: json)
      stub_update(status: 500, reason: "backendError")

      Youtube::Publisher.new(feed.reload).publish!

      assert old.reload.published?
      assert old.waiting?
      assert_includes Youtube::Publisher.unfinished_feed_ids, feed.id
    end

    it "makes a replaced video private when its episode leaves the feed" do
      old
      replacement = publisher.replace!(old)
      episode.update_column(:published_at, nil)
      stub_request(:get, videos_url).with(query: hash_including(id: old.video_id))
        .to_return(status: 200, body: {items: [resource(old)]}.to_json, headers: json)
      update = stub_update(part: "status")
      stub_playlist_removal

      Youtube::Publisher.new(feed.reload).publish!

      assert_requested update
      assert old.reload.archived?
      assert replacement.reload.pending?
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
        assert_includes Youtube::Publisher.unfinished_feed_ids, feed.id
      end
    end
  end

  describe ".sweep!" do
    it "carries on with the feeds that have unfinished videos" do
      video = create_video(status: "processing")
      stub_list(resource(video))
      done_podcast = create(:podcast, prx_account_uri: podcast.prx_account_uri)
      done_feed = done_podcast.default_feed
      create(:youtube_channel_feed_binding, feed: done_feed, credential: create(:youtube_credential, account_id: podcast.account_id))
      create(:youtube_config, feed: done_feed)
      create(:hls_video_episode, podcast: done_podcast, published_at: 1.day.ago)

      Youtube::Publisher.sweep!

      assert video.reload.published?
      assert_empty Youtube::Video.where(feed: done_feed)
    end

    it "returns to a feed for a call that failed" do
      video = create_video(retry_after: 1.minute.ago, error_count: 2, last_error: "backendError")
      episode.update!(title: "A New Title")
      stub_list(resource(video))
      update = stub_update

      Youtube::Publisher.sweep!

      assert_requested update
      assert_nil video.reload.retry_after
      assert_nil video.last_error
      assert_equal 0, video.error_count
      assert_empty Youtube::Publisher.unfinished_feed_ids
    end

    it "skips feeds that stopped publishing" do
      create_video(status: "processing")
      config.update!(publish_enabled: false)

      Youtube::Publisher.sweep!

      assert_no_api_calls
    end

    it "carries on after a feed fails" do
      video = create_video(status: "processing")
      stub_list(resource(video))
      broken_podcast = create(:podcast, prx_account_uri: podcast.prx_account_uri)
      broken_feed = broken_podcast.default_feed
      create(:youtube_channel_feed_binding, feed: broken_feed, credential: create(:youtube_credential, account_id: podcast.account_id))
      create(:youtube_config, feed: broken_feed)
      create(:youtube_video, episode: create(:hls_video_episode, podcast: broken_podcast), feed: broken_feed, status: "pending")
      failed = []
      # called as each feed's publisher
      broken = -> { (failed << feed.id) && raise("unexpected") if feed.id == broken_feed.id }

      Youtube::Publisher.stub_any_instance(:adopt_videos, broken) do
        Youtube::Publisher.sweep!
      end

      assert_equal [broken_feed.id], failed
      assert video.reload.published?
    end
  end
end
