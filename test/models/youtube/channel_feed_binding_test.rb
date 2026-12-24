require "test_helper"

describe Youtube::ChannelFeedBinding do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }

  it "takes its channel from the credential" do
    binding = Youtube::ChannelFeedBinding.create!(feed: feed, credential: credential)

    assert_equal "UC1", binding.channel_id

    other = create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC2")
    binding.update!(credential: other)

    assert_equal "UC2", binding.channel_id
  end

  it "requires a credential of the podcast's account" do
    other_account = create(:youtube_credential, account_id: podcast.account_id + 1)
    binding = Youtube::ChannelFeedBinding.new(feed: feed, credential: other_account)

    refute binding.valid?
    assert_includes binding.errors.details[:credential], {error: :wrong_account}
  end

  it "binds one feed of a podcast to a channel" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    other_feed = create(:public_feed, podcast: podcast, label: "Other")
    binding = Youtube::ChannelFeedBinding.new(feed: other_feed, credential: credential)

    refute binding.valid?
    assert_equal :channel_taken, binding.errors.details[:credential].first[:error]
  end

  it "lets other podcasts in the account use the channel" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    other_podcast = create(:podcast, prx_account_uri: podcast.prx_account_uri)

    assert Youtube::ChannelFeedBinding.new(feed: other_podcast.default_feed, credential: credential).valid?
  end

  it "frees the channel when its feed is deleted" do
    create(:youtube_channel_feed_binding, feed: feed, credential: credential)
    other_feed = create(:public_feed, podcast: podcast, label: "Other")
    create(:youtube_config, feed: feed)

    feed.destroy

    assert_empty Youtube::ChannelFeedBinding.where(feed_id: feed.id)
    assert_empty Youtube::Config.where(feed_id: feed.id)
    assert Youtube::ChannelFeedBinding.new(feed: other_feed, credential: credential).valid?
  end

  it "does not bind megaphone feeds" do
    megaphone_feed = create(:megaphone_feed, podcast: podcast)
    binding = Youtube::ChannelFeedBinding.new(feed: megaphone_feed, credential: credential)

    refute binding.valid?
    assert_includes binding.errors.details[:feed], {error: :not_connectable}
  end

  it "links to its playlist" do
    binding = Youtube::ChannelFeedBinding.new(playlist_id: "PL123")

    assert_equal "https://www.youtube.com/playlist?list=PL123", binding.playlist_url
    assert_nil Youtube::ChannelFeedBinding.new.playlist_url
  end
end
