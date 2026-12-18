require "test_helper"

describe Youtube::EpisodeConfig do
  let(:episode) { create(:episode) }
  let(:config) { Youtube::EpisodeConfig.new(episode: episode) }

  it "is valid with nothing set" do
    assert config.valid?
    assert_nil config.description
  end

  it "leaves visibility, category and playlists to the feed unless they are chosen" do
    config.assign_attributes(privacy_status: "", category_id: " ", playlist_ids: {"UC1" => "", "UC2" => " PL2 "})

    assert config.valid?
    assert_nil config.privacy_status
    assert_nil config.category_id
    assert_equal({"UC2" => "PL2"}, config.playlist_ids)
    assert_equal "PL2", config.playlist_id("UC2")
    assert_nil config.playlist_id("UC1")

    config.playlist_ids = nil
    assert_equal({}, config.playlist_ids)
  end

  it "only has the visibilities youtube does" do
    config.privacy_status = "unlisted"
    assert config.valid?

    config.privacy_status = "hidden"
    refute config.valid?
  end

  it "belongs to one episode" do
    config.save!

    refute Youtube::EpisodeConfig.new(episode: episode).valid?
    assert_equal config, episode.reload.youtube_config
  end

  it "treats a blank description as not written" do
    config.description = "\r\n"

    assert_nil config.description
  end

  it "tidies what was written" do
    config.description = "One\r\nTwo\n"

    assert_equal "One\nTwo", config.description
  end

  it "has no title of its own" do
    refute_respond_to config, :title
  end

  it "counts the description in bytes" do
    config.description = "é" * 2500
    assert config.valid?

    config.description = "é" * 2501
    refute config.valid?
    assert_equal ["Too long - use 5,000 characters or fewer"], config.errors[:description]
  end

  it "refuses characters youtube does not accept" do
    config.description = "a > b"

    refute config.valid?
    assert_equal ["Can't contain < or >"], config.errors[:description]
  end

  describe "following the episode" do
    let(:episode) { create(:episode, title: "The Title", description: "<p>Hello <b>there</b></p>") }

    it "does not keep a description saved as the episode's own" do
      config.update!(description: "Hello there\r\n")

      assert_nil config.reload.description
      assert_equal "Hello there", config.default_description
    end

    it "keeps a description that differs from the episode's" do
      config.update!(description: "Hello")

      assert_equal "Hello", config.reload.description
    end

    it "does not keep what a form only showed, when the episode's own description changes with it" do
      episode.description = "<p>New words</p>"
      config.assign_attributes(description: "Hello there\r\n", offered_description: "Hello there")

      assert config.valid?
      assert_nil config.description
    end

    it "does not hold up a save over a description it was only shown" do
      episode.description = "<p>1 &lt; 2</p>"
      config.assign_attributes(description: "1 < 2", offered_description: "1 < 2")

      assert config.valid?
      assert_nil config.description
    end

    it "offers the description with the footer of the episode's youtube feed" do
      feed = episode.feeds.first
      feed.update!(episode_footer: "Support us")
      create(:youtube_channel_feed_binding, feed: feed, credential: create(:youtube_credential, account_id: episode.podcast.account_id))
      create(:youtube_config, feed: feed)

      assert_equal "Hello there\n\nSupport us", config.default_description
    end
  end
end
