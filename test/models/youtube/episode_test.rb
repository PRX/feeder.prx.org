require "test_helper"

describe Youtube::Episode do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:binding) { create(:youtube_channel_feed_binding, feed: feed, credential: credential) }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:feeder_episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }
  let(:episode) { Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed.reload) }

  before do
    binding
    config.update_column(:publish_after, 1.week.ago)
  end

  def digest
    Youtube::Metadata.new(feeder_episode, feed).digest
  end

  def create_video(**attrs)
    defaults = {video_id: "vid1", status: :published, metadata_digest: digest}
    create(:youtube_video, episode: feeder_episode, feed: feed, credential: credential, **defaults.merge(attrs))
  end

  def resource(status)
    {"id" => "vid1", "snippet" => {"title" => "On YouTube"}, "status" => status}
  end

  def current_status
    Youtube::EpisodeDeliveryStatus.current(feeder_episode, channel_id: "UC1")
  end

  def sync_log
    Youtube::SyncLog.episodes.find_by(feeder_id: feeder_episode.id, external_show_id: "UC1")
  end

  it "is for an episode on a feed's channel" do
    assert_equal "UC1", episode.channel_id
    assert_equal feeder_episode, episode.feeder_episode
    assert_kind_of Integrations::Base::Episode, episode
  end

  it "has nothing for an episode that was never uploaded" do
    assert_nil episode.video
    assert_nil episode.status
    assert_nil episode.delivery_status
    assert episode.delivery_status(true).new_record?
    assert_nil episode.sync_log
    assert episode.integration_new?
    refute episode.synced_with_integration?
    refute episode.error_state?
    assert_nil episode.url
  end

  it "reads the video, its delivery status and its sync log" do
    video = create_video

    assert_equal video, episode.video
    assert_equal episode, episode.video.youtube_episode
    assert_equal current_status, episode.delivery_status
    assert_equal sync_log, episode.sync_log
    assert_equal "vid1", episode.sync_log.external_id
    assert_equal "public", episode.privacy_status
    assert_equal "processed", episode.upload_status
    assert_equal "https://www.youtube.com/watch?v=vid1", episode.url
    assert episode.synced_with_integration?
    refute episode.integration_new?
  end

  it "takes records it is handed in place of looking them up" do
    video = create_video
    status = current_status
    given = Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed, video: video, replaced: [], delivery_status: status, sync_log: sync_log, live: false, scheduled: false, candidate: false)

    assert_no_queries do
      assert_equal video, given.video
      assert_equal status, given.delivery_status
      assert given.published?
      refute given.live?
    end

    assert given.reload.live?
  end

  describe "#status" do
    it "is pending, then uploading, until youtube has the file" do
      video = create_video(video_id: nil, status: :pending)
      assert episode.pending?

      video.update!(upload_session_uri: "https://example.com/session")
      assert episode.reload.uploading?
    end

    it "is failed when feeder stopped the upload" do
      create_video(video_id: nil, status: :failed, failure_reason: "tooLong")

      assert episode.failed?
      assert episode.error_state?
      assert_equal "tooLong", episode.failure_reason
    end

    it "is processing until youtube says otherwise" do
      create_video(status: :processing)

      assert episode.processing?
      refute episode.error_state?
    end

    it "is ready, published or archived by what feeder has done with it" do
      video = create_video(status: :ready)
      assert episode.ready?

      video.update!(published_at: Time.current)
      assert episode.reload.published?

      video.update!(archived_at: Time.current)
      assert episode.reload.archived?
    end

    it "is failed or rejected when youtube says so" do
      create_video(status: :failed, failure_reason: "codec")
      assert episode.failed?
      assert_equal "codec", episode.failure_reason

      episode.record_remote(resource("uploadStatus" => "rejected", "rejectionReason" => "duplicate"))
      assert episode.rejected?
      assert_equal "duplicate", episode.rejection_reason
      assert episode.error_state?
    end

    it "is missing when youtube no longer has it" do
      create_video(status: :missing)

      assert episode.missing?
      assert episode.error_state?
      assert_nil episode.url
    end

    it "goes by the video, not the one it is replacing" do
      create_video(video_id: "old", superseded_at: 1.minute.ago)
      Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: feeder_episode.id, external_show_id: "UC1", external_id: "old", api_response: resource("uploadStatus" => "rejected"))
      create_video(video_id: nil, status: :pending)

      assert episode.pending?
      assert_empty episode.remote
      assert_nil episode.upload_status
    end
  end

  describe "#record_remote" do
    it "is ready once youtube has processed it" do
      create_video(status: :processing)
      assert_equal 0, episode.delivery_status.asset_processing_attempts

      episode.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "private"))

      assert episode.ready?
      assert_nil current_status.asset_processing_attempts
      assert current_status.uploaded?
      assert_equal "On YouTube", sync_log.api_response.dig("snippet", "title")
      assert_equal "private", episode.privacy_status
      assert_in_delta Time.current, episode.sync_log.updated_at, 5.seconds
    end

    it "counts each look while youtube is still processing" do
      create_video(status: :processing)

      episode.record_remote(resource("uploadStatus" => "uploaded"))
      episode.record_remote(resource("uploadStatus" => "uploaded"))

      assert episode.processing?
      assert_equal 2, current_status.asset_processing_attempts
      assert_equal 3, episode.delivery_statuses.count
    end

    it "keeps its place when it is only looked at again" do
      create_video(status: :published)
      rows = episode.delivery_statuses.count

      episode.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "unlisted"))

      assert episode.published?
      assert_equal "unlisted", episode.privacy_status
      assert_equal rows, episode.delivery_statuses.count
    end

    it "records why youtube failed or rejected it" do
      video = create_video(status: :processing, retry_after: 1.hour.from_now)

      episode.record_remote(resource("uploadStatus" => "failed", "failureReason" => "codec"))

      assert episode.failed?
      assert_equal "codec", episode.failure_reason
      assert_nil video.reload.retry_after
      assert_nil video.failure_reason
      refute current_status.processing?

      episode.record_remote(resource("uploadStatus" => "rejected", "rejectionReason" => "duplicate"))
      assert episode.rejected?
      assert_equal "duplicate", episode.rejection_reason
    end

    it "is missing when youtube no longer has it" do
      create_video(status: :published)

      episode.record_remote(nil)

      assert episode.missing?
      assert_equal({"id" => "vid1", "notFound" => true}, sync_log.api_response)
      assert_equal "vid1", sync_log.external_id

      episode.record_remote(resource("uploadStatus" => "deleted"))
      assert episode.missing?
    end

    it "is found again when youtube returns it" do
      create_video(status: :missing, published_at: 1.day.ago)

      episode.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "public"))

      assert episode.published?
    end
  end

  it "marks an upload of the episode's file, once" do
    episode.mark_for_upload!
    episode.mark_for_upload!

    assert_equal 1, episode.delivery_statuses.count
    refute current_status.uploaded?
    refute current_status.delivered?
    assert_equal feeder_episode.uncut.url, current_status.source_url
    assert_equal feeder_episode.uncut.file_size, current_status.source_size
    assert episode.source_current?
  end

  it "logs the video youtube was sent, and waits on its processing" do
    create_video(video_id: "vid1", status: :pending)

    episode.mark_as_uploaded!(resource("uploadStatus" => "uploaded", "privacyStatus" => "private"))

    assert episode.processing?
    assert current_status.uploaded?
    refute current_status.delivered?
    assert_equal "vid1", sync_log.external_id
    assert_equal "UC1", sync_log.external_show_id
    assert_equal "uploaded", episode.upload_status
  end

  it "is outdated once the episode has another file" do
    video = create_video(video_id: nil, status: :pending)
    refute episode.outdated?

    video.update!(video_id: "vid1")
    refute episode.reload.outdated?
    assert episode.source_current?

    episode.update_delivery_status(source_url: "http://some/older-file.mp4")
    assert episode.outdated?
    assert episode.delivery_status.needs_media_version?
    assert episode.needs_media_version?
  end

  it "drops an upload that never reached youtube" do
    video = create_video(video_id: nil, status: :pending)

    episode.drop_upload!

    refute Youtube::Video.exists?(video.id)
    assert_nil episode.video
    assert_nil current_status
  end

  it "keeps the delivery status of an episode with an earlier video" do
    create_video(video_id: "old", superseded_at: 1.minute.ago)
    Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: feeder_episode.id, external_show_id: "UC1", external_id: "old")
    create_video(video_id: nil, status: :pending)

    episode.drop_upload!

    assert_nil episode.video
    assert current_status.present?
  end

  describe "#undelivered_since" do
    it "is nothing without a delivery status, or once delivered" do
      assert_nil episode.undelivered_since

      create_video
      assert_nil episode.undelivered_since
    end

    it "is when the video first had work left" do
      create_video(video_id: nil, status: :pending)
      Youtube::EpisodeDeliveryStatus.where(episode_id: feeder_episode.id).update_all(created_at: 3.hours.ago)
      episode.video.update!(video_id: "vid1")
      episode.mark_as_uploaded!(resource("uploadStatus" => "uploaded"))
      episode.record_remote(resource("uploadStatus" => "uploaded"))

      assert_in_delta 3.hours.ago, episode.undelivered_since, 5.seconds
    end

    it "starts again after the video was last delivered" do
      video = create_video
      Youtube::EpisodeDeliveryStatus.where(episode_id: feeder_episode.id).update_all(created_at: 3.hours.ago)

      video.update!(metadata_digest: "an-older-digest")
      episode.reload.sync_delivery_status!

      assert_in_delta Time.current, episode.undelivered_since, 5.seconds
    end
  end

  it "logs a video that youtube failed, rejected or lost, when it finds out" do
    create_video

    logs = capture_json_logs do
      episode.record_remote(resource("uploadStatus" => "rejected", "rejectionReason" => "duplicate"))
      episode.record_remote(resource("uploadStatus" => "rejected", "rejectionReason" => "duplicate"))
    end

    assert_equal ["YouTube video rejected"], logs.map { |line| line["msg"] }
    assert_equal 50, logs.first["level"]
    assert_equal "duplicate", logs.first["reason"]
    assert_equal "vid1", logs.first["youtube_video_id"]
    assert_equal feeder_episode.id, logs.first["episode_id"]
  end

  describe "where the episode stands in its feed" do
    it "is live once released" do
      assert episode.live?
      assert episode.scheduled?
      assert episode.candidate?
    end

    it "is scheduled, and due a video, ahead of its release" do
      feeder_episode.update!(published_at: 1.day.from_now)

      refute episode.live?
      assert episode.scheduled?
      assert episode.candidate?
    end

    it "is not due a video from before the feed began publishing" do
      refute episode.not_publishable?

      feeder_episode.update!(published_at: 1.month.ago)
      refute episode.candidate?
      assert episode.not_publishable?
    end

    it "may yet be due a video as a draft, and is past that with one" do
      feeder_episode.update!(published_at: nil)
      refute episode.not_publishable?

      feeder_episode.update!(published_at: 1.month.ago)
      create_video
      refute episode.reload.not_publishable?
    end

    it "is not due a video as a draft, without a file, or outside the feed" do
      feeder_episode.update!(published_at: nil)
      refute episode.candidate?

      feeder_episode.update!(published_at: 1.day.ago)
      feeder_episode.uncut.update!(status: "processing")
      refute episode.reload.candidate?

      feeder_episode.uncut.update!(status: "complete")
      feeder_episode.update!(feeds: [])
      refute Youtube::Episode.new(feeder_episode: feeder_episode.reload, feed: feed).candidate?
    end
  end

  describe "#work" do
    it "has an upload for an episode due a video" do
      assert_equal [:upload], episode.work
      assert episode.unfinished?

      feeder_episode.update!(published_at: 1.month.ago)
      assert_empty episode.reload.work
    end

    it "has the upload until youtube has the file" do
      video = create_video(video_id: nil, status: :pending)
      assert_equal [:upload], episode.work

      video.update!(upload_session_uri: "https://example.com/session")
      assert_equal [:upload], episode.reload.work
    end

    it "has nothing for an upload feeder stopped" do
      create_video(video_id: nil, status: :failed, failure_reason: "uploadRefused")

      assert_empty episode.work
      refute episode.unfinished?
    end

    it "has the upload again once what stopped it is fixed" do
      credential.update!(long_uploads_status: "disallowed")
      create_video(video_id: nil, status: :failed, failure_reason: "tooLong")
      assert_empty episode.work
      refute episode.fixed?

      credential.update!(long_uploads_status: "allowed")
      fixed = Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed.reload)
      assert fixed.fixed?
      assert_equal [:upload], fixed.work
    end

    it "has the upload again once details youtube would refuse are fixed" do
      feeder_episode.update!(title: "a" * 200)
      create_video(video_id: nil, status: :failed, failure_reason: "invalidMetadata")
      assert_empty episode.work

      feeder_episode.update!(title: "Short enough")
      assert_equal [:upload], Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed).work
    end

    it "has a stopped upload to drop once the episode has another file" do
      create_video(video_id: nil, status: :failed, failure_reason: "uploadRefused")
      episode.update_delivery_status(source_url: "http://some/older-file.mp4")

      assert_equal [:upload], episode.work
    end

    it "has the check on a video youtube is processing" do
      create_video(status: :processing)

      assert_equal [:processing], episode.work
    end

    it "has nothing for a video youtube failed, rejected or lost" do
      create_video(status: :failed, failure_reason: "codec")
      assert_empty episode.work

      episode.record_remote(resource("uploadStatus" => "rejected"))
      assert_empty episode.work

      episode.record_remote(nil)
      assert_empty episode.work
      refute episode.unfinished?
    end

    it "has a processed video to make live once its episode is released" do
      create_video(status: :ready)

      assert_equal [:go_live], episode.work
    end

    it "holds a video uploaded ahead of its release" do
      feeder_episode.update!(published_at: 1.day.from_now)
      create_video(status: :ready)

      assert_empty episode.work
      assert episode.delivered?
    end

    it "has nothing for a live video that is in line with its episode" do
      create_video

      assert_empty episode.work
      assert episode.delivered?
    end

    it "has a thumbnail to set once the episode's is processed" do
      video = create_video
      thumbnail = create(:episode_preview_image, episode: feeder_episode, status: "processing")
      assert_empty episode.work

      thumbnail.update!(status: "complete")
      assert_equal [:thumbnail], Youtube::Episode.new(feeder_episode: feeder_episode.reload, feed: feed).work

      video.update!(thumbnail_digest: thumbnail.digest)
      assert_empty Youtube::Episode.new(feeder_episode: feeder_episode.reload, feed: feed).work
    end

    it "has no thumbnail to set from the episode's cover image" do
      create(:episode_image, episode: feeder_episode)
      create_video

      assert_nil episode.thumbnail
      assert_nil episode.thumbnail_digest
      assert_empty episode.work
    end

    it "has no thumbnail to set once the episode's is deleted" do
      thumbnail = create(:episode_preview_image, episode: feeder_episode)
      create_video(thumbnail_digest: thumbnail.digest)
      thumbnail.destroy

      assert_nil Youtube::Episode.new(feeder_episode: feeder_episode.reload, feed: feed).thumbnail
      assert_empty Youtube::Episode.new(feeder_episode: feeder_episode.reload, feed: feed).work
    end

    it "has a thumbnail to set ahead of going live" do
      create(:episode_preview_image, episode: feeder_episode)
      create_video(status: :ready)

      assert_equal %i[thumbnail go_live], episode.work
    end

    it "has a thumbnail to set on a video uploaded ahead of its release" do
      feeder_episode.update!(published_at: 1.day.from_now)
      create(:episode_preview_image, episode: feeder_episode)
      create_video(status: :ready)

      assert_equal [:thumbnail], episode.work
    end

    it "has no thumbnail to set on a video that left the feed" do
      create(:episode_preview_image, episode: feeder_episode)
      create_video
      feeder_episode.update!(published_at: nil)

      assert_equal [:archive], episode.work
    end

    it "has details to send when the episode's have changed" do
      create_video(metadata_digest: "an-older-digest")
      assert_equal [:details], episode.work

      feeder_episode.update!(title: "a" * 200)
      assert_empty Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed).work
    end

    it "has the feed's playlist to add a live video to" do
      binding.update!(playlist_id: "PL1")
      video = create_video

      assert_equal [:playlist], episode.work

      video.update!(playlist_item_id: "item1")
      assert_empty episode.reload.work
    end

    it "has a video to make private when its episode leaves the feed" do
      create_video
      feeder_episode.update!(published_at: nil)
      assert_equal [:archive], episode.work

      config.update!(on_unpublish: "leave")
      assert_empty Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed.reload).work
    end

    it "has nothing more for a video it made private" do
      create_video(status: :archived)
      feeder_episode.update!(published_at: nil)

      assert_empty episode.work
    end

    it "has an archived video to make live when its episode returns" do
      create_video(status: :archived)

      assert_equal [:go_live], episode.work
    end

    it "leaves a live video that was made private on youtube" do
      create_video(privacy_status: "private")

      assert_empty episode.work
    end

    it "has a new upload for an outdated video when the feed says to replace" do
      create_video
      episode.update_delivery_status(source_url: "http://some/older-file.mp4")
      assert_empty episode.work
      refute episode.replace_outdated?

      config.update!(on_media_change: "replace")
      replacing = Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed.reload)
      assert replacing.replace_outdated?
      assert_equal [:upload], replacing.work
    end

    it "has a new upload for a file youtube failed, whatever the feed says" do
      create_video(status: :failed, failure_reason: "codec")
      assert_empty episode.work

      episode.update_delivery_status(source_url: "http://some/older-file.mp4")
      assert_equal [:upload], episode.work
    end

    it "has a replaced video to take down once the new one is live" do
      create_video(video_id: "old", superseded_at: 1.minute.ago)
      video = create_video(video_id: "new", status: :ready)
      assert_equal [:go_live], episode.work
      assert_equal ["old"], episode.replaced.map(&:video_id)

      video.update!(published_at: Time.current)
      assert_equal [:retire], episode.reload.work
    end

    it "has a replaced video to take down when its episode leaves the feed" do
      create_video(video_id: "old", superseded_at: 1.minute.ago)
      create_video(video_id: nil, status: :pending)
      feeder_episode.update!(published_at: nil)

      assert_equal [:upload, :retire], episode.work
    end

    it "has a call that is waiting to be made again" do
      video = create_video(retry_after: 1.hour.from_now, error_count: 50)
      assert_equal [:retry], episode.work

      video.update!(retry_after: 1.month.ago)
      assert_equal [:retry], episode.reload.work
    end

    it "has a replaced video's call to make again" do
      create_video(video_id: "old", superseded_at: 1.minute.ago, retry_after: 1.hour.from_now)
      create_video(video_id: "new")

      assert_equal [:retire, :retry], episode.work
    end
  end

  describe "#private_on_youtube?" do
    it "is a published video that someone made private on youtube" do
      create_video(privacy_status: "private")
      assert episode.private_on_youtube?
    end

    it "is not one that is public, or meant to be private" do
      create_video(privacy_status: "public")
      refute episode.private_on_youtube?

      episode.record_remote(resource("uploadStatus" => "processed", "privacyStatus" => "private"))
      config.update!(privacy_status: "private")
      refute Youtube::Episode.new(feeder_episode: feeder_episode, feed: feed.reload).private_on_youtube?
    end

    it "is not one feeder made private, or has yet to publish" do
      create_video(status: :archived)
      refute episode.private_on_youtube?

      episode.video.destroy!
      create_video(status: :ready)
      refute episode.reload.private_on_youtube?
    end
  end

  describe "what went wrong" do
    it "says why a change was not sent to youtube" do
      create_video
      assert_nil episode.details_problem

      feeder_episode.update_column(:title, "a" * 101)

      assert_equal "The title is longer than YouTube's 100 characters", episode.reload.details_problem
      refute episode.description_refused?

      feeder_episode.update_column(:title, "Short enough")

      assert_nil episode.reload.details_problem
    end

    it "can be fixed by a plain text description when the episode's own was not sent" do
      create_video
      feeder_episode.update_column(:description, "<p>1 &lt; 2</p>")

      assert_match(/has a < or >/, episode.reload.details_problem)
      assert episode.description_refused?

      feeder_episode.update!(plain_text_description: "1 is less than 2")

      assert_nil episode.reload.details_problem
      refute episode.description_refused?
    end

    it "can be fixed by a plain text description when the episode's own stopped the upload" do
      video = create_video(video_id: nil, status: :failed, failure_reason: "invalidMetadata")
      refute episode.description_refused?

      feeder_episode.update_column(:description, "<p>1 &lt; 2</p>")
      assert episode.reload.description_refused?

      video.update!(failure_reason: "sourceMissing")
      refute episode.reload.description_refused?
    end

    it "says why a thumbnail was not set, until it is changed" do
      thumbnail = create(:episode_preview_image, episode: feeder_episode)
      video = create_video
      assert_nil episode.thumbnail_error

      video.update!(thumbnail_digest: thumbnail.digest, thumbnail_error: "YouTube could not use this image as a thumbnail.")
      assert_equal "YouTube could not use this image as a thumbnail.", episode.reload.thumbnail_error

      create(:episode_preview_image, episode: feeder_episode, original_url: "test/fixtures/other.png")
      feeder_episode.reload
      assert_nil episode.reload.thumbnail_error
    end
  end

  describe "#replaceable?" do
    it "is when the video is outdated, missing or failed" do
      video = create_video
      refute episode.replaceable?

      episode.update_delivery_status(source_url: "http://some/older-file.mp4")
      assert episode.reload.replaceable?

      episode.update_delivery_status(source_url: feeder_episode.uncut.url)
      refute episode.reload.replaceable?
      episode.record_remote(nil)
      assert episode.reload.replaceable?

      video.update!(video_id: nil, failure_reason: "sourceMissing")
      assert episode.reload.failed?
      assert episode.replaceable?
    end

    it "is not for a video youtube rejected" do
      create_video(status: :rejected, source_url: "http://some/older-file.mp4")

      assert episode.outdated?
      refute episode.replaceable?
    end

    it "is not without a file, a connection or a place in the feed" do
      create_video(source_url: "http://some/older-file.mp4")
      assert episode.replaceable?

      feeder_episode.uncut.update_column(:status, "processing")
      feeder_episode.reload
      refute episode.reload.replaceable?
      feeder_episode.uncut.update_column(:status, "complete")
      feeder_episode.reload

      config.update!(publish_enabled: false)
      feed.reload
      refute episode.reload.replaceable?
      config.update!(publish_enabled: true)
      feed.reload
      assert episode.reload.replaceable?

      credential.mark_revoked!
      feed.reload
      refute episode.reload.connected?
      refute episode.replaceable?
    end
  end

  describe "#in_progress?" do
    it "is while a video is on its way to youtube" do
      assert episode.in_progress?

      video = create_video(video_id: nil, status: :uploading)
      assert episode.reload.in_progress?

      video.destroy!
      create_video(status: :processing)
      assert episode.reload.in_progress?
    end

    it "is not once youtube has processed it, or it has stopped" do
      video = create_video
      refute episode.in_progress?

      video.update!(video_id: nil, failure_reason: "tooLong")
      refute episode.reload.in_progress?
    end

    it "is not for an episode that is due nothing, or on a channel that needs reconnecting" do
      feeder_episode.update_column(:published_at, 2.weeks.ago)
      refute episode.in_progress?

      feeder_episode.update_column(:published_at, 1.day.ago)
      feeder_episode.reload
      assert episode.reload.in_progress?

      credential.mark_revoked!
      feed.reload
      refute episode.reload.in_progress?
    end
  end

  describe "#sync_delivery_status!" do
    it "marks an episode due a video as not uploaded" do
      episode.sync_delivery_status!

      refute current_status.uploaded?
      refute current_status.delivered?
      assert_equal feeder_episode.uncut.url, current_status.source_url
    end

    it "leaves an episode that is due nothing without a status" do
      feeder_episode.update!(published_at: 1.month.ago)

      episode.sync_delivery_status!

      assert_nil current_status
    end

    it "is delivered once nothing is left to do" do
      video = create_video(status: :ready)
      episode.sync_delivery_status!
      assert current_status.uploaded?
      refute current_status.delivered?

      video.update!(published_at: Time.current)
      episode.reload.sync_delivery_status!
      assert current_status.delivered?
    end

    it "is not delivered once the episode changes" do
      video = create_video
      assert current_status.delivered?

      video.update!(metadata_digest: "an-older-digest")
      episode.reload.sync_delivery_status!

      assert current_status.uploaded?
      refute current_status.delivered?
    end

    it "is not delivered when youtube failed, rejected or lost the video" do
      create_video
      episode.record_remote(resource("uploadStatus" => "rejected"))

      episode.sync_delivery_status!

      assert current_status.uploaded?
      refute current_status.delivered?
    end

    it "adds a row only when something changed" do
      create_video
      rows = episode.delivery_statuses.count

      episode.sync_delivery_status!
      episode.sync_delivery_status!

      assert_equal rows, episode.delivery_statuses.count
    end
  end
end
