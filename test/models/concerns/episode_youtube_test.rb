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
