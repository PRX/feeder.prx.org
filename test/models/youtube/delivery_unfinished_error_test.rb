require "test_helper"

describe Youtube::DeliveryUnfinishedError do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }

  before do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    create(:youtube_config, feed: feed)
  end

  def unfinished_episode(since)
    episode = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
    video = create(:youtube_video, episode: episode, feed: feed.reload, credential: credential, video_id: "vid-#{episode.id}", status: "processing")
    Youtube::EpisodeDeliveryStatus.where(episode_id: episode.id).update_all(created_at: since)
    video.youtube_episode
  end

  it "knows the episodes and how long the longest has waited" do
    recent = unfinished_episode(5.minutes.ago)
    older = unfinished_episode(2.hours.ago)

    error = Youtube::DeliveryUnfinishedError.new([recent, older])

    assert_equal [recent, older].map { |episode| episode.feeder_episode.id }, error.episode_ids
    assert_equal podcast.id, error.podcast_id
    assert_in_delta 2.hours.to_i, error.wait_duration, 5
    assert_match(/Unfinished: Episodes: \[\d+, \d+\]/, error.message)
  end

  it "logs louder the longer the videos go unfinished" do
    assert_equal :info, Youtube::DeliveryUnfinishedError.new([unfinished_episode(59.minutes.ago)]).log_level
    assert_equal :warn, Youtube::DeliveryUnfinishedError.new([unfinished_episode(61.minutes.ago)]).log_level
    assert_equal :warn, Youtube::DeliveryUnfinishedError.new([unfinished_episode(5.hours.ago)]).log_level
    assert_equal :error, Youtube::DeliveryUnfinishedError.new([unfinished_episode(7.hours.ago)]).log_level
  end

  it "logs what is unfinished" do
    episode = unfinished_episode(2.hours.ago)

    logs = capture_json_logs { Youtube::DeliveryUnfinishedError.new([episode]).log_error! }

    assert_equal "YouTube videos unfinished", logs.first["msg"]
    assert_equal 40, logs.first["level"]
    assert_equal podcast.id, logs.first["podcast_id"]
    assert_equal [episode.feeder_episode.id], logs.first["episode_ids"]
  end

  it "has waited no time for an episode without a delivery status" do
    episode = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
    facade = Youtube::Episode.new(feeder_episode: episode, feed: feed.reload)

    error = Youtube::DeliveryUnfinishedError.new([facade])

    assert_equal 0, error.wait_duration
    assert_equal :info, error.log_level
  end
end
