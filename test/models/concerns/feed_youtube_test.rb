require "test_helper"

describe FeedYoutube do
  include ActiveJob::TestHelper

  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:binding) { create(:youtube_channel_feed_binding, feed: feed, credential: credential) }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }
  let(:youtube_feed) do
    binding
    config.update_column(:publish_after, 1.week.ago)
    feed.reload
  end

  describe "#integration_types" do
    it "has youtube once the feed has its settings" do
      assert_empty feed.integration_types
      assert_equal [:youtube], youtube_feed.integration_types
    end

    it "has youtube while publishing is paused" do
      youtube_feed.youtube_config.update!(publish_enabled: false)

      assert_equal [:youtube], youtube_feed.integration_types
      refute youtube_feed.publish_integration?(:youtube)
    end

    it "comes after the feed's apple delivery" do
      apple_feed = create(:apple_feed, podcast: podcast)
      create(:youtube_channel_feed_binding, feed: apple_feed, credential: credential)
      create(:youtube_config, feed: apple_feed)

      assert_equal [:apple, :youtube], apple_feed.reload.integration_types
      assert_equal apple_feed.delegated_delivery_config, apple_feed.integration_config(:apple)
      assert_equal apple_feed.youtube_config, apple_feed.integration_config(:youtube)
    end
  end

  it "has the youtube settings as the integration's config" do
    assert_equal youtube_feed.youtube_config, youtube_feed.integration_config(:youtube)
    assert_nil youtube_feed.integration_config(:apple)
    refute youtube_feed.integration_config(:youtube).sync_blocks_rss
  end

  it "publishes the integration while the feed publishes to youtube" do
    assert youtube_feed.publish_integration?(:youtube)
    refute youtube_feed.publish_integration?(:apple)
    assert podcast.reload.publish_to_integration?(:youtube)

    credential.mark_revoked!
    refute youtube_feed.reload.publish_integration?(:youtube)
  end

  describe "#integration_episode" do
    it "is the episode on the feed's channel" do
      youtube_episode = youtube_feed.integration_episode(episode, :youtube)

      assert_kind_of Youtube::Episode, youtube_episode
      assert_equal episode, youtube_episode.feeder_episode
      assert_equal "UC1", youtube_episode.channel_id
      assert_nil youtube_feed.integration_episode(episode, :apple)
    end

    it "is nothing for a feed that is not connected" do
      assert_nil feed.integration_episode(episode, :youtube)
      refute feed.integration_episode?(episode, :youtube)
    end

    it "counts an episode that has, or is due, a video" do
      older = create(:hls_video_episode, podcast: podcast, published_at: 1.month.ago)
      audio = create(:episode_with_media, podcast: podcast, published_at: 1.day.ago)

      assert youtube_feed.integration_episode?(episode, :youtube)
      refute youtube_feed.integration_episode?(older, :youtube)
      refute youtube_feed.integration_episode?(audio, :youtube)
      assert_equal [youtube_feed], episode.integration_feeds(:youtube)

      create(:youtube_video, episode: older, feed: youtube_feed, credential: credential, video_id: "vid1", status: "published")
      assert youtube_feed.integration_episode?(older, :youtube)
    end
  end

  describe "#publish_integration!" do
    it "has nothing to do when every video is in order" do
      episode.update!(published_at: 1.month.ago)

      assert_nil youtube_feed.publish_integration!(:youtube)
      assert_no_enqueued_jobs only: Youtube::PublishJob
    end

    it "starts the job and reports the videos with work left" do
      episode

      error = assert_raises(Youtube::DeliveryUnfinishedError) { youtube_feed.publish_integration!(:youtube) }

      assert_equal [episode.id], error.episode_ids
      assert_enqueued_with(job: Youtube::PublishJob, args: [youtube_feed])
      refute Youtube::EpisodeDeliveryStatus.current(episode, channel_id: "UC1").delivered?
      # the job does the rest
      assert_nil episode.youtube_video("UC1")
      assert_not_requested :any, /googleapis/
    end

    it "takes the options other integrations are given" do
      episode.update!(published_at: 1.month.ago)

      assert_nil youtube_feed.publish_integration!(:youtube, heartbeat: -> {})
    end

    it "does nothing while publishing is paused" do
      episode
      youtube_feed.youtube_config.update!(publish_enabled: false)

      assert_nil youtube_feed.publish_integration!(:youtube)
      assert_no_enqueued_jobs only: Youtube::PublishJob
    end
  end

  # youtube takes its files from storage, not from the feed
  it "serves no drafts for youtube" do
    private_feed = create(:private_feed, podcast: podcast)
    create(:youtube_channel_feed_binding, feed: private_feed, credential: credential)
    create(:youtube_config, feed: private_feed)

    assert private_feed.reload.publish_integration?(:youtube)
    refute private_feed.serve_drafts
  end

  it "still serves drafts for a feed's apple delivery" do
    apple_feed = create(:apple_feed, podcast: podcast)
    drafts = apple_feed.serve_drafts
    create(:youtube_channel_feed_binding, feed: apple_feed, credential: credential)
    create(:youtube_config, feed: apple_feed)

    assert_equal drafts, apple_feed.reload.serve_drafts
  end

  it "does not add new episodes to a feed for its youtube settings" do
    other = create(:public_feed, podcast: podcast)
    create(:youtube_channel_feed_binding, feed: other, credential: credential)
    create(:youtube_config, feed: other)

    created = create(:episode, podcast: podcast.reload)

    assert_equal [feed.id], created.reload.feed_ids
  end

  describe "#with_youtube_publish_lock" do
    it "runs the block and gives the lock back" do
      ran = []

      assert(youtube_feed.with_youtube_publish_lock { ran << :first })
      assert(youtube_feed.with_youtube_publish_lock { ran << :second })
      assert_equal [:first, :second], ran
    end

    it "does not run while another connection holds the lock" do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect(config.slice(:host, :port, :user, :password).merge(dbname: config[:database]).compact)
      other.exec("SELECT pg_advisory_lock(#{AdvisoryLocks::FEED_YOUTUBE_PUBLISHING_ADVISORY_LOCK_TYPE}, #{youtube_feed.id})")
      ran = []

      refute(youtube_feed.with_youtube_publish_lock { ran << :held })
      assert_empty ran

      # the podcast's own publishing lock is another one
      other_feed = create(:public_feed, podcast: podcast)
      assert(other_feed.with_youtube_publish_lock { ran << :other })
    ensure
      other&.close
    end

    it "gives the lock back when the block raises" do
      assert_raises(RuntimeError) { youtube_feed.with_youtube_publish_lock { raise "unexpected" } }

      assert(youtube_feed.with_youtube_publish_lock { :done })
    end
  end
end
