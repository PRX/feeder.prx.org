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

  describe "#youtube_candidate?" do
    it "is a video episode, even before its file is ready" do
      assert create(:hls_video_episode, uncut_status: "processing").youtube_candidate?
    end

    it "is a passthru episode with a video file" do
      episode = create(:episode, medium: "passthru", segment_count: 1)
      create(:content, episode: episode, status: "complete", medium: "video", mime_type: "video/mp4", original_url: "s3://prx-testing/test/video.mp4")

      assert episode.reload.youtube_candidate?
    end

    it "is not an audio episode" do
      refute create(:episode_with_media).youtube_candidate?

      passthru = create(:episode, medium: "passthru", segment_count: 1)
      create(:content, episode: passthru, status: "complete")

      refute passthru.reload.youtube_candidate?
    end
  end
end
