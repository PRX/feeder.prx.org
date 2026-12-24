require "test_helper"

describe Api::PodcastRepresenter do
  let(:podcast) { create(:podcast, guid: "someguid") }
  let(:representer) { Api::PodcastRepresenter.new(podcast) }
  let(:json) { JSON.parse(representer.to_json) }

  it "includes basic properties" do
    assert_equal json["path"], podcast.path
  end

  it "includes itunes categories" do
    refute_nil json["itunesCategories"]
    assert_equal json["itunesCategories"].first["name"], "Leisure"
  end

  it "includes owner" do
    assert_equal json["owner"]["name"], "Jesse Thorn"
    assert_equal json["owner"]["email"], "jesse@maximumfun.org"
  end

  it "includes categories" do
    assert_includes json["categories"], "Humor"
  end

  it "includes itunes image" do
    assert_equal json["itunesImage"]["href"], "http://some.where/test/fixtures/valid_series_image.jpg"
  end

  it "includes feed image" do
    assert_equal json["feedImage"]["href"], "http://some.where/test/fixtures/valid_feed_image.png"
  end

  it "includes whether it is made for kids and contains paid promotion" do
    assert_nil json["madeForKids"]

    podcast.assign_attributes(made_for_kids: true, paid_product_placement: false)
    declared = JSON.parse(Api::PodcastRepresenter.new(podcast).to_json)

    assert_equal true, declared["madeForKids"]
    assert_equal false, declared["paidProductPlacement"]
  end

  it "includes the ai-generated content declaration" do
    assert_nil json["aiContent"]

    podcast.ai_content = true

    assert_equal true, JSON.parse(Api::PodcastRepresenter.new(podcast).to_json)["aiContent"]
  end

  it "includes serial v. episodic ordering" do
    assert_equal json["serialOrder"], false
  end

  it "includes itunes block" do
    assert_equal json["itunesBlock"], false
  end

  it "includes podcast guid" do
    assert_equal json["guid"], "someguid"
  end

  it "includes locations" do
    create(:location, owner: podcast)
    podcast.locations.reload

    expected = {"name" => "Austin", "rel" => "creator", "latitude" => 30.2711286, "longitude" => -97.7436995, "osm" => "R113314", "country" => "US"}
    assert_equal [expected], json["locations"]
  end

  it "has links" do
    assert_equal json["_links"]["self"]["href"], "/api/v1/podcasts/#{podcast.id}"
    assert_equal json["_links"]["prx:account"]["href"], "https://id.prx.org#{podcast.prx_account_uri}"
  end
end
