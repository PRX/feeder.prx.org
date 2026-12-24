require "test_helper"

describe Youtube::PublishJob do
  include ActiveJob::TestHelper

  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    config.update_column(:publish_after, 1.week.ago)
  end

  # Hold the feed's lock as another worker would, from its own connection
  def with_lock_held_elsewhere
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect(config.slice(:host, :port, :user, :password).merge(dbname: config[:database]).compact)
    other.exec("SELECT pg_advisory_lock(#{AdvisoryLocks::FEED_YOUTUBE_PUBLISHING_ADVISORY_LOCK_TYPE}, #{feed.id})")
    yield
  ensure
    other&.close
  end

  it "is queued with the publishing jobs" do
    assert_equal PublishFeedJob.new.queue_name, Youtube::PublishJob.new.queue_name
  end

  it "brings the feed's videos in line" do
    episode

    logs = capture_json_logs { Youtube::PublishJob.perform_now(feed.reload) }

    video = episode.youtube_video("UC1")
    assert video
    assert_enqueued_with(job: Youtube::UploadVideoJob, args: [video])
    refute video.youtube_episode.delivery_status.uploaded?
    done = logs.find { |line| line["msg"] == "Completed YouTube publish" }
    assert_equal 1, done["videos"]
    assert_equal 1, done["unfinished"]
    assert_includes done["tags"], "feed:#{feed.id}"
  end

  it "does nothing for a feed that stopped publishing" do
    episode
    config.update!(publish_enabled: false)

    Youtube::PublishJob.perform_now(feed.reload)

    assert_nil episode.youtube_video("UC1")
  end

  it "does nothing for a feed whose channel needs reconnecting" do
    episode
    credential.mark_revoked!

    Youtube::PublishJob.perform_now(feed.reload)

    assert_nil episode.youtube_video("UC1")
  end

  it "leaves the feed to a run that is already going" do
    episode

    logs = with_lock_held_elsewhere do
      capture_json_logs { Youtube::PublishJob.perform_now(feed.reload) }
    end

    assert_nil episode.youtube_video("UC1")
    assert logs.any? { |line| line["msg"] == "YouTube publish is already running" }
    refute logs.any? { |line| line["msg"] == "Starting YouTube publish" }
  end

  it "runs again once the other has finished" do
    episode
    with_lock_held_elsewhere { Youtube::PublishJob.perform_now(feed.reload) }

    Youtube::PublishJob.perform_now(feed.reload)

    assert episode.youtube_video("UC1")
  end

  it "gives the lock back when publishing fails" do
    Youtube::Publisher.stub_any_instance(:publish!, -> { raise "unexpected" }) do
      assert_raises(RuntimeError) { Youtube::PublishJob.new.perform(feed.reload) }
    end

    assert feed.with_youtube_publish_lock { :done }
  end
end
