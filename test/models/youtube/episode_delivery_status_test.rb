require "test_helper"

describe Youtube::EpisodeDeliveryStatus do
  let(:episode) { create(:hls_video_episode) }
  let(:channel) { "UCchannel" }

  it "is the youtube kind of delivery status" do
    status = Integrations::EpisodeDeliveryStatus.create!(episode: episode, integration: :youtube, youtube_channel_id: channel)

    assert_instance_of Youtube::EpisodeDeliveryStatus, status
    assert_instance_of Youtube::EpisodeDeliveryStatus, Integrations::EpisodeDeliveryStatus.find(status.id)
    assert_equal [status], Youtube::EpisodeDeliveryStatus.where(id: status.id)
  end

  it "needs a channel" do
    status = Youtube::EpisodeDeliveryStatus.new(episode: episode)
    refute status.valid?
    assert status.errors.added?(:youtube_channel_id, :blank)

    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true) { status.save!(validate: false) }
    end
    assert_instance_of PG::CheckViolation, error.cause
  end

  it "leaves other integrations without a channel" do
    status = create(:megaphone_episode_delivery_status, episode: episode)
    assert_nil status.reload.youtube_channel_id
  end

  describe ".update_status" do
    it "adds a row for each change, and the latest is current" do
      assert_nil Youtube::EpisodeDeliveryStatus.current(episode, channel_id: channel)
      assert Youtube::EpisodeDeliveryStatus.current_or_default(episode, channel_id: channel).new_record?

      first = Youtube::EpisodeDeliveryStatus.update_status(episode, {source_url: "http://some/file.mp4"}, channel_id: channel)
      second = Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: channel)

      refute_equal first, second
      assert_equal second, Youtube::EpisodeDeliveryStatus.current(episode, channel_id: channel)
      assert second.uploaded?
      refute second.delivered?
      assert_equal "http://some/file.mp4", second.source_url
      assert_equal channel, second.youtube_channel_id
      assert_equal 2, Youtube::EpisodeDeliveryStatus.where(episode: episode).count
    end

    it "keeps each channel's status apart" do
      Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: channel)
      other = Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: false}, channel_id: "UCother")

      assert Youtube::EpisodeDeliveryStatus.current(episode, channel_id: channel).uploaded?
      assert_equal other, Youtube::EpisodeDeliveryStatus.current(episode, channel_id: "UCother")
    end

    it "is apart from the episode's other integrations" do
      megaphone = create(:megaphone_episode_delivery_status, episode: episode)
      Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: channel)

      assert_equal megaphone, Megaphone::EpisodeDeliveryStatus.current(episode)
      refute Megaphone::EpisodeDeliveryStatus.current(episode).uploaded?
    end
  end

  it "finds the latest status of many episodes at once" do
    other = create(:hls_video_episode, podcast: episode.podcast)
    Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: false}, channel_id: channel)
    latest = Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: channel)
    others = Youtube::EpisodeDeliveryStatus.update_status(other, {uploaded: false}, channel_id: channel)
    Youtube::EpisodeDeliveryStatus.update_status(other, {uploaded: true}, channel_id: "UCother")

    found = Youtube::EpisodeDeliveryStatus.latest([episode.id, other.id], channel_id: channel)

    assert_equal [latest, others].sort_by(&:id), found.sort_by(&:id)
  end

  it "forgets a channel's statuses" do
    Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: channel)
    kept = Youtube::EpisodeDeliveryStatus.update_status(episode, {uploaded: true}, channel_id: "UCother")

    Youtube::EpisodeDeliveryStatus.delete_status(episode, channel_id: channel)

    assert_equal [kept], Youtube::EpisodeDeliveryStatus.where(episode: episode)
  end

  it "is processing from the upload until youtube is done" do
    status = build(:youtube_episode_delivery_status, episode: episode)
    refute status.processing?

    status.uploaded = true
    assert status.processing?

    status.asset_processing_attempts = 3
    assert status.processing?

    status.asset_processing_attempts = nil
    refute status.processing?
  end

  it "goes by the episode's file, not its media version" do
    status = build(:youtube_episode_delivery_status, episode: episode, source_url: episode.uncut.url)
    assert status.has_media_version?
    refute status.needs_media_version?

    status.source_url = "http://some/other.mp4"
    refute status.has_media_version?

    status.source_url = nil
    refute status.has_media_version?
  end
end
