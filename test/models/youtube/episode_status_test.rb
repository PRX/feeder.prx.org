require "test_helper"

describe Youtube::EpisodeStatus do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:binding) { create(:youtube_channel_feed_binding, feed: feed, credential: credential) }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }

  before do
    binding
    config.update_column(:publish_after, 1.week.ago)
  end

  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  def create_video(**attrs)
    create(:youtube_video, episode: episode, feed: feed, credential: credential, **attrs)
  end

  def status
    Youtube::EpisodeStatus.new(episode.reload, feed.reload)
  end

  # The whole file has reached youtube
  def finish_upload(video, video_id = "vid1")
    video.update!(video_id: video_id, upload_session_uri: nil, uploaded_at: Time.current)
    video.youtube_episode.mark_as_uploaded!("id" => video_id, "status" => {"uploadStatus" => "uploaded"})
  end

  # What youtube returns for the video
  def record(video, upload: "processed", privacy: "public", **status)
    remote = {"uploadStatus" => upload, "privacyStatus" => privacy}.merge(status.stringify_keys)
    video.youtube_episode.record_remote("id" => video.video_id, "status" => remote)
  end

  def replace_file(video)
    video.youtube_episode.update_delivery_status(source_url: "http://some/older-file.mp4")
  end

  describe ".for_episode" do
    it "has a status for each feed that publishes the episode to youtube" do
      other = create(:public_feed, podcast: podcast)
      episode.update!(feeds: [feed, other])

      statuses = Youtube::EpisodeStatus.for_episode(episode)

      assert_equal [feed], statuses.map(&:feed)
      assert_equal :pending, statuses.first.status
    end

    it "leaves out audio episodes" do
      audio = create(:episode_with_media, podcast: podcast, published_at: 1.day.ago)

      assert_empty Youtube::EpisodeStatus.for_episode(audio)
    end

    it "leaves out feeds that are not publishing, unless they have a video" do
      config.update!(publish_enabled: false)
      assert_empty Youtube::EpisodeStatus.for_episode(episode)

      create_video(video_id: "vid1", status: "published")
      assert_equal [:published], Youtube::EpisodeStatus.for_episode(episode.reload).map(&:status)
    end

    it "keeps the video of an episode that left the feed" do
      create_video(video_id: "vid1", status: "archived", privacy_status: "private")
      episode.update!(feeds: [])

      assert_equal [:archived], Youtube::EpisodeStatus.for_episode(episode.reload).map(&:status)
    end

    it "is empty when youtube is not set up" do
      Youtube.stub(:enabled_for?, false) do
        assert_empty Youtube::EpisodeStatus.for_episode(episode)
      end
    end
  end

  describe "before there is a video" do
    it "is pending once the episode has a release time and a file" do
      assert_equal :pending, status.status
      assert status.in_progress?
      assert_nil status.url
      assert_nil status.checked_at
    end

    it "is not published for a draft" do
      episode.update_column(:published_at, nil)

      assert_equal :not_published, status.status
      refute status.in_progress?
    end

    it "is not included when released before publishing was turned on" do
      episode.update_column(:published_at, 2.weeks.ago)

      assert_equal :not_publishable, status.status
      assert_equal :not_publishable, status.hint
    end

    it "is incomplete until the file is processed" do
      episode.uncut.update_column(:status, "processing")

      assert_equal :incomplete, status.status
    end

    it "is disconnected when the channel needs reconnecting" do
      credential.mark_revoked!

      assert_equal :disconnected, status.status
    end
  end

  describe "with a video" do
    it "follows the video" do
      video = create_video
      steps = {
        pending: -> {},
        uploading: -> { video.update!(upload_session_uri: "https://upload.test/session") },
        processing: -> { finish_upload(video) },
        ready: -> { record(video) },
        published: -> { video.update!(published_at: Time.current) },
        archived: -> { video.update!(archived_at: Time.current) },
        rejected: -> { record(video, upload: "rejected") },
        missing: -> { video.youtube_episode.record_remote(nil) }
      }

      steps.each do |name, step|
        step.call
        assert_equal name, status.status
        assert_equal %i[pending uploading processing].include?(name), status.in_progress?
      end
    end

    it "links to the video with its privacy" do
      create_video(video_id: "vid1", status: "published", privacy_status: "unlisted", checked_at: 1.hour.ago)

      assert_equal "https://www.youtube.com/watch?v=vid1", status.url
      assert_equal "unlisted", status.privacy
      assert_in_delta 1.hour.ago, status.checked_at, 5.seconds
      assert_nil status.hint
    end

    it "does not link to a video that is gone" do
      create_video(video_id: "vid1", status: "missing")

      assert_nil status.url
      assert_equal :missing, status.hint
    end

    it "explains a video waiting for its release" do
      episode.update_column(:published_at, 1.day.from_now)
      create_video(video_id: "vid1", status: "ready", privacy_status: "private")

      assert_equal :ready, status.status
      assert_equal :ready, status.hint
    end

    it "says when a video was made private on youtube itself" do
      video = create_video(video_id: "vid1", status: "published", privacy_status: "private")

      assert_equal :archived, status.status
      assert_equal :private_on_youtube, status.hint

      video.update!(archived_at: Time.current)
      assert_equal :archived, status.hint

      video.update!(archived_at: nil)
      config.update!(privacy_status: "private")
      assert_equal :published, status.status
    end

    it "is outdated when the episode's file changes" do
      replace_file(create_video(video_id: "vid1", status: "published"))

      assert_equal :outdated, status.status
      assert_equal :outdated, status.hint
      assert_equal "https://www.youtube.com/watch?v=vid1", status.url
    end

    it "is too long when the channel cannot take it" do
      create_video(status: "failed", failure_reason: "tooLong", last_error: "This channel can only upload videos up to 15 minutes long.")

      assert_equal :too_long, status.status
      assert_match(/15 minutes/, status.error)
      assert_nil status.failure_reason
    end

    it "gives youtube's reason for a failure or rejection" do
      video = create_video(video_id: "vid1", status: "failed", failure_reason: "codec")
      assert_equal :failed, status.status
      assert_equal "codec", status.failure_reason
      assert_nil status.error

      record(video, upload: "rejected", rejectionReason: "duplicate")
      assert_equal :rejected, status.status
      assert_equal "duplicate", status.rejection_reason
      assert_nil status.failure_reason
    end

    it "waits for quota" do
      video = create_video(status: "pending")

      with_cache do
        Youtube::Quota.exhaust!(:uploads)
        assert_equal :waiting_for_quota, status.status
        refute status.in_progress?

        video.update!(upload_session_uri: "https://upload.test/session")
        assert_equal :uploading, status.status

        finish_upload(video)
        record(video, privacy: "private")
        assert_equal :ready, status.status

        Youtube::Quota.exhaust!(:queries)
        assert_equal :waiting_for_quota, status.status
      end
    end

    it "is disconnected while an upload cannot carry on" do
      create_video(status: "uploading")
      credential.mark_revoked!

      assert_equal :disconnected, status.status
    end

    it "says why a change was not sent to youtube" do
      video = create_video(video_id: "vid1", status: "published", privacy_status: "public")
      video.update!(metadata_digest: Youtube::Metadata.new(episode, feed).digest)
      assert_nil status.details_problem

      episode.update_column(:title, "a" * 101)

      assert_equal "The title is longer than YouTube's 100 characters", status.details_problem
      refute status.description_fixable?

      episode.update_column(:title, "Short enough")

      assert_nil status.details_problem
    end

    it "can be fixed by a plain text description when the episode's own was not sent" do
      video = create_video(video_id: "vid1", status: "published", privacy_status: "public")
      video.update!(metadata_digest: Youtube::Metadata.new(episode, feed).digest)

      episode.update_column(:description, "<p>1 &lt; 2</p>")

      assert_match(/has a < or >/, status.details_problem)
      assert status.description_fixable?

      episode.create_youtube_config!(description: "1 is less than 2")

      assert_nil status.details_problem
      refute status.description_fixable?
    end

    it "says why a thumbnail was not set, until it is changed" do
      create(:youtube_thumbnail, episode: episode)
      episode.create_youtube_config!(thumbnail_source: "upload")
      video = create_video(video_id: "vid1", status: "published", privacy_status: "public")
      assert_nil status.thumbnail_error

      video.update!(thumbnail_digest: episode.youtube_config.thumbnail_digest, thumbnail_error: "YouTube could not use this image as a thumbnail.")
      assert_equal "YouTube could not use this image as a thumbnail.", status.thumbnail_error

      create(:youtube_thumbnail, episode: episode, original_url: "test/fixtures/other.png")
      assert_nil status.thumbnail_error
    end

    it "can be fixed by a plain text description when the episode's own stopped the upload" do
      video = create_video(failure_reason: "invalidMetadata", last_error: "The description has a < or >")
      refute status.description_fixable?

      episode.update_column(:description, "<p>1 &lt; 2</p>")
      assert status.description_fixable?

      video.update!(failure_reason: "sourceMissing")
      refute status.description_fixable?
    end

    it "can be replaced when it is outdated, missing or failed" do
      video = create_video(video_id: "vid1", status: "published", privacy_status: "public")
      refute status.replaceable?

      replace_file(video)
      assert status.replaceable?

      video.youtube_episode.update_delivery_status(source_url: episode.uncut.url)
      refute status.replaceable?
      video.youtube_episode.record_remote(nil)
      assert status.replaceable?

      video.update!(video_id: nil, failure_reason: "sourceMissing")
      assert_equal :failed, status.status
      assert status.replaceable?
    end

    it "cannot be replaced without a file, a connection or a place in the feed" do
      replace_file(create_video(video_id: "vid1", status: "published"))
      assert status.replaceable?

      episode.uncut.update_column(:status, "processing")
      refute status.replaceable?
      episode.uncut.update_column(:status, "complete")

      config.update!(publish_enabled: false)
      refute status.replaceable?
      config.update!(publish_enabled: true)

      episode.update!(feeds: [])
      refute status.replaceable?
    end

    it "knows the video that is being replaced" do
      old = create_video(video_id: "vid1", status: "published")
      replace_file(old)
      assert_nil status.replaced_video

      Youtube::Publisher.new(feed.reload).replace!(status.youtube_episode)

      assert_equal :pending, status.status
      assert_equal old, status.replaced_video

      old.update!(archived_at: Time.current)
      assert_nil status.replaced_video
    end

    it "lists the breaks and removed sections of an uploaded video" do
      episode.uncut.update_column(:segmentation, [[nil, 60.5], [60.5, 300], [320.25, nil]])
      video = create_video(status: "uploading")

      assert_empty status.ad_breaks
      assert_empty status.removed_sections

      finish_upload(video)

      assert_equal [60.5, 300], status.ad_breaks
      assert_equal [[300, 320.25]], status.removed_sections
    end
  end
end
