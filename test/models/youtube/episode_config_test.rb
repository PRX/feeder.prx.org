require "test_helper"

describe Youtube::EpisodeConfig do
  let(:episode) { create(:episode) }
  let(:config) { Youtube::EpisodeConfig.new(episode: episode) }

  it "is valid with nothing set" do
    assert config.valid?
    assert_nil config.description
    assert_nil config.made_for_kids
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

  describe "the thumbnail" do
    it "is left to youtube unless one is chosen" do
      create(:youtube_thumbnail, episode: episode)
      create(:episode_image, episode: episode)

      assert config.thumbnail_none?
      assert_nil config.thumbnail
      assert_nil config.thumbnail_digest
    end

    it "is the episode's image when that is chosen" do
      image = create(:episode_image, episode: episode)
      config.thumbnail_source = "episode_image"

      assert_equal image, config.thumbnail
      assert_equal Digest::SHA256.hexdigest(image.url), config.thumbnail_digest
    end

    it "is the image uploaded for youtube when that is chosen" do
      create(:episode_image, episode: episode)
      thumbnail = create(:youtube_thumbnail, episode: episode)
      config.thumbnail_source = "upload"

      assert_equal thumbnail, config.thumbnail
    end

    it "waits for the image to be processed" do
      thumbnail = create(:youtube_thumbnail, episode: episode, status: "processing")
      config.thumbnail_source = "upload"
      assert_nil config.thumbnail

      thumbnail.update!(status: "complete")
      assert_equal thumbnail, Youtube::EpisodeConfig.new(episode: episode.reload, thumbnail_source: "upload").thumbnail
    end

    it "is not an image youtube does not take" do
      create(:episode_image, episode: episode, format: "gif")
      config.thumbnail_source = "episode_image"

      assert_nil config.thumbnail
    end

    it "changes digest with the image" do
      create(:youtube_thumbnail, episode: episode)
      config.thumbnail_source = "upload"
      digest = config.thumbnail_digest

      create(:youtube_thumbnail, episode: episode, original_url: "test/fixtures/other.png")

      refute_equal digest, Youtube::EpisodeConfig.new(episode: episode.reload, thumbnail_source: "upload").thumbnail_digest
    end

    it "only has the sources there are" do
      config.thumbnail_source = "a-frame"

      refute config.valid?
    end
  end

  it "leaves each declaration to the feed until it is made" do
    config.update!(made_for_kids: false, paid_product_placement: true)

    assert_equal false, config.reload.made_for_kids
    assert_equal true, config.paid_product_placement
    assert_nil config.contains_synthetic_media
  end
end
