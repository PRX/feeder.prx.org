require "test_helper"

describe Youtube::EpisodeConfig do
  let(:episode) { create(:episode) }
  let(:config) { Youtube::EpisodeConfig.new(episode: episode) }

  it "is valid with nothing set" do
    assert config.valid?
    assert_nil config.title
    assert_nil config.made_for_kids
  end

  it "belongs to one episode" do
    config.save!

    refute Youtube::EpisodeConfig.new(episode: episode).valid?
    assert_equal config, episode.reload.youtube_config
  end

  it "treats blank details as not written" do
    config.assign_attributes(title: "  ", description: "\r\n")

    assert_nil config.title
    assert_nil config.description
  end

  it "tidies what was written" do
    config.assign_attributes(title: "  On   YouTube ", description: "One\r\nTwo\n")

    assert_equal "On YouTube", config.title
    assert_equal "One\nTwo", config.description
  end

  it "keeps the title to youtube's length" do
    config.title = "a" * 100
    assert config.valid?

    config.title = "a" * 101
    refute config.valid?
    assert_equal ["Longer than YouTube's 100 characters"], config.errors[:title]
  end

  it "counts the description in bytes" do
    config.description = "é" * 2500
    assert config.valid?

    config.description = "é" * 2501
    refute config.valid?
    assert_equal ["Longer than YouTube's 5,000 characters"], config.errors[:description]
  end

  it "refuses characters youtube does not accept" do
    config.assign_attributes(title: "1 < 2", description: "a > b")

    refute config.valid?
    assert_equal ["YouTube does not accept < or >"], config.errors[:title]
    assert_equal ["YouTube does not accept < or >"], config.errors[:description]
  end

  it "leaves each declaration to the feed until it is made" do
    config.update!(made_for_kids: false, paid_product_placement: true)

    assert_equal false, config.reload.made_for_kids
    assert_equal true, config.paid_product_placement
    assert_nil config.contains_synthetic_media
    assert_nil config.notify_subscribers
  end
end
