require "test_helper"

describe EpisodeYoutube do
  describe "#youtube_source" do
    it "is the uploaded video of a video episode" do
      episode = create(:hls_video_episode)

      assert_equal episode.uncut, episode.youtube_source
    end

    it "waits for the video to finish processing" do
      episode = create(:hls_video_episode, uncut_status: "processing")

      assert_nil episode.youtube_source
    end

    it "is the video file of a passthru episode" do
      episode = create(:episode, medium: "passthru", segment_count: 1)
      content = create(:content, episode: episode, status: "complete", medium: "video", mime_type: "video/mp4", original_url: "s3://prx-testing/test/video.mp4")

      assert_equal content, episode.reload.youtube_source
    end

    it "is nothing for audio" do
      assert_nil create(:episode_with_media).youtube_source

      passthru = create(:episode, medium: "passthru", segment_count: 1)
      create(:content, episode: passthru, status: "complete")

      assert_nil passthru.reload.youtube_source
    end
  end

  describe "#plain_text_description" do
    let(:episode) { create(:episode, title: "The Title", description: "<p>Hello <b>there</b></p>") }

    it "is not written to begin with" do
      assert_nil episode.plain_text_description
      assert_equal "Hello there", episode.default_plain_text_description
    end

    it "treats a blank one as not written" do
      episode.plain_text_description = "\r\n"

      assert_nil episode.plain_text_description
    end

    it "tidies what was written" do
      episode.plain_text_description = "One\r\nTwo\n"

      assert_equal "One\nTwo", episode.plain_text_description
    end

    it "counts it in bytes" do
      episode.plain_text_description = "é" * 2500
      assert episode.valid?

      episode.plain_text_description = "é" * 2501
      refute episode.valid?
      assert_equal ["Too long - use 5,000 characters or fewer"], episode.errors[:plain_text_description]
    end

    it "refuses characters youtube does not accept" do
      episode.plain_text_description = "a > b"

      refute episode.valid?
      assert_equal ["Can't contain < or >"], episode.errors[:plain_text_description]
    end

    it "does not keep one saved as the episode's own" do
      episode.update!(plain_text_description: "Hello there\r\n")

      assert_nil episode.reload.plain_text_description
    end

    it "keeps one that differs from the episode's" do
      episode.update!(plain_text_description: "Hello")

      assert_equal "Hello", episode.reload.plain_text_description
    end

    it "does not keep what a form only showed, when the episode's own description changes with it" do
      episode.assign_attributes(description: "<p>New words</p>", plain_text_description: "Hello there\r\n", offered_plain_text_description: "Hello there")

      assert episode.valid?
      assert_nil episode.plain_text_description
    end

    it "does not hold up a save over one it was only shown" do
      episode.assign_attributes(description: "<p>1 &lt; 2</p>", plain_text_description: "1 < 2", offered_plain_text_description: "1 < 2")

      assert episode.valid?
      assert_nil episode.plain_text_description
    end

    it "is left alone by a save that does not change it" do
      episode.update_column(:plain_text_description, "Hello there")

      episode.update!(subtitle: "Changed")

      assert_equal "Hello there", episode.reload.plain_text_description
    end

    it "offers the description with the footer of the episode's youtube feed" do
      feed = episode.feeds.first
      feed.update!(episode_footer: "Support us")
      create(:youtube_channel_feed_binding, feed: feed, credential: create(:youtube_credential, account_id: episode.podcast.account_id))
      create(:youtube_config, feed: feed)

      assert_equal "Hello there\n\nSupport us", episode.reload.default_plain_text_description
    end
  end

  describe "#youtube_episodes" do
    let(:podcast) { create(:podcast) }
    let(:feed) { podcast.default_feed }
    let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
    let(:config) { create(:youtube_config, feed: feed) }
    let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }

    before do
      create(:youtube_channel_feed_binding, feed: feed, credential: credential)
      config.update_column(:publish_after, 1.week.ago)
    end

    def create_video(**attrs)
      create(:youtube_video, episode: episode, feed: feed, credential: credential, **attrs)
    end

    it "has one for each feed that publishes the episode to youtube" do
      other = create(:public_feed, podcast: podcast)
      episode.update!(feeds: [feed, other])

      found = episode.youtube_episodes

      assert_equal [feed], found.map(&:feed)
      assert_kind_of Youtube::Episode, found.first
      assert_equal "UC1", found.first.channel_id
    end

    it "leaves out audio episodes" do
      audio = create(:episode_with_media, podcast: podcast, published_at: 1.day.ago)

      assert_empty audio.youtube_episodes
    end

    it "leaves out feeds that are not publishing, unless they have a video" do
      config.update!(publish_enabled: false)
      assert_empty episode.reload.youtube_episodes

      video = create_video(video_id: "vid1", status: "published")
      assert_equal [video], episode.reload.youtube_episodes.map(&:video)
    end

    it "keeps the video of an episode that left the feed" do
      video = create_video(video_id: "vid1", status: "archived")
      episode.update!(feeds: [])

      assert_equal [video], episode.reload.youtube_episodes.map(&:video)
    end
  end
end
