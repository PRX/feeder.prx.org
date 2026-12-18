require "test_helper"

describe Youtube::Metadata do
  let(:podcast) { create(:podcast, categories: ["Comedy"]) }
  let(:feed) { podcast.default_feed }
  let(:episode) { create(:episode, podcast: podcast, title: "The Title", description: "<p>Hello <b>there</b></p>", categories: []) }
  let(:config) { create(:youtube_config, feed: feed) }
  let(:meta) { Youtube::Metadata.new(episode, feed) }

  before { config }

  it "sends the title as it was written" do
    assert_equal "The Title", meta.title
    assert_empty meta.problems
  end

  it "writes the description as plain text, with its links" do
    episode.description = '<p>Read <a href="https://prx.org/more">more</a> at <a href="https://prx.org">https://prx.org</a></p><p>Thanks</p>'

    assert_equal "Read more (https://prx.org/more) at https://prx.org\n\nThanks", meta.description
  end

  it "writes lists out as lines" do
    episode.description = "<div>Today:</div><ul><li>Rivers</li><li>Lakes</li></ul>"

    assert_equal "Today:\n\n* Rivers\n* Lakes", meta.description
  end

  it "adds the feed's episode footer" do
    feed.episode_footer = "Support us"

    assert_equal "Hello there\n\nSupport us", meta.description
  end

  it "sets the footer apart whatever the description ends with" do
    episode.description = "<div>Hello <b>there</b></div>"
    feed.episode_footer = 'Support us at <a href="https://prx.org/give">PRX</a>'

    assert_equal "Hello there\n\nSupport us at PRX (https://prx.org/give)", meta.description
  end

  it "has no description to send for an episode without one" do
    episode.assign_attributes(description: nil, subtitle: nil, title: nil)

    assert_equal "", meta.default_description
  end

  it "reports what youtube would refuse" do
    episode.title = "a" * 101
    episode.description = "b" * 5001

    assert_equal %i[title_too_long description_too_long], meta.problems
    assert_equal 101, meta.title.length
    assert_match(/longer than YouTube's 100 characters and the description/, meta.problem_message)
  end

  it "reports characters youtube does not accept" do
    episode.title = "1 < 2"

    assert_equal %i[forbidden_characters], meta.problems
  end

  it "counts the description in bytes" do
    episode.description = "é" * 2501

    assert_equal %i[description_too_long], meta.problems
  end

  it "never shortens or cleans what was written" do
    episode.title = "1 < 2 #{"a" * 100}"

    assert_equal episode.title, meta.title
    assert_equal %i[title_too_long forbidden_characters], meta.problems
  end

  describe "with the episode's own youtube config" do
    let(:episode_config) { episode.build_youtube_config }

    it "sends the plain text description written for the episode" do
      episode_config.description = "Watch this"

      assert_equal "Watch this", meta.description
      assert_equal "Hello there", meta.default_description
      assert_equal "The Title", meta.title
    end

    it "follows the episode where none was written" do
      episode_config.description = " "

      assert_equal "Hello there", meta.description
    end

    it "fixes a description youtube would refuse" do
      episode.description = "<p>1 &lt; 2</p>"
      assert_equal %i[forbidden_characters], meta.problems
      assert meta.description_problem?

      episode_config.description = "1 is less than 2"
      fixed = Youtube::Metadata.new(episode, feed)

      assert_empty fixed.problems
      refute fixed.description_problem?
    end

    it "cannot fix a title youtube would refuse" do
      episode.title = "a" * 101

      assert_equal %i[title_too_long], meta.problems
      refute meta.description_problem?
    end

    it "declares what the episode says over its podcast" do
      podcast.assign_attributes(made_for_kids: true, paid_product_placement: false)
      episode.assign_attributes(made_for_kids: false, paid_product_placement: true)

      refute meta.made_for_kids
      assert meta.paid_product_placement
    end

    it "declares what the podcast says where the episode says nothing" do
      podcast.assign_attributes(made_for_kids: true, paid_product_placement: true)

      assert meta.made_for_kids
      assert meta.paid_product_placement
    end

    it "declares no where neither has said" do
      assert_equal false, meta.made_for_kids
      assert_equal false, meta.paid_product_placement
      refute_respond_to config, :made_for_kids
      refute_respond_to episode_config, :paid_product_placement
    end

    it "discloses altered or synthetic content where ai-generated content is declared" do
      refute meta.contains_synthetic_media

      podcast.ai_content = true
      assert meta.contains_synthetic_media

      episode.ai_content = false
      refute meta.contains_synthetic_media

      podcast.ai_content = nil
      episode.ai_content = true
      assert meta.contains_synthetic_media
      refute_respond_to config, :contains_synthetic_media
      refute_respond_to episode_config, :contains_synthetic_media
    end

    it "leaves notifying subscribers to the feed" do
      assert meta.notify_subscribers

      config.notify_subscribers = false

      refute Youtube::Metadata.new(episode, feed).notify_subscribers
      refute_respond_to episode_config, :notify_subscribers
    end
  end

  describe "#tags" do
    it "uses the podcast's categories when the episode has none" do
      assert_equal ["Comedy"], meta.tags
    end

    it "uses the episode's categories, without the ones youtube drops" do
      episode.categories = ["News", "adfree", "x", "news", "World Affairs"]

      assert_equal ["News", "World Affairs"], meta.tags
    end

    it "keeps as many as fit youtube's limit" do
      episode.categories = (1..30).map { |n| "category number #{n.to_s.rjust(2, "0")}" }

      tags = meta.tags
      counted = tags.sum { |tag| tag.length + 2 } + tags.size - 1

      assert_equal 23, tags.size
      assert_operator counted, :<=, 500
      assert_operator counted + 21, :>, 500
    end
  end

  describe "#digest" do
    it "changes with anything sent to youtube" do
      digest = meta.digest

      assert_equal digest, Youtube::Metadata.new(episode, feed).digest

      episode.title = "Another Title"
      refute_equal digest, Youtube::Metadata.new(episode, feed).digest

      episode.title = "The Title"
      podcast.made_for_kids = true
      refute_equal digest, Youtube::Metadata.new(episode, feed).digest
    end

    it "changes with the episode's plain text description and its declarations" do
      digest = meta.digest

      episode.build_youtube_config(description: "Watch this")
      described = Youtube::Metadata.new(episode, feed).digest
      refute_equal digest, described

      episode.paid_product_placement = true
      refute_equal described, Youtube::Metadata.new(episode, feed).digest
    end

    it "does not change with the privacy options" do
      digest = meta.digest

      config.assign_attributes(privacy_status: "private", on_unpublish: "leave", notify_subscribers: false)

      assert_equal digest, Youtube::Metadata.new(episode, feed).digest
    end
  end

  describe "#insert_body" do
    it "is the video resource for a new upload" do
      config.update!(category_id: "22")
      podcast.assign_attributes(made_for_kids: true, paid_product_placement: true)

      body = meta.insert_body(privacy_status: "private")

      assert_equal({title: "The Title", description: "Hello there", tags: ["Comedy"], categoryId: "22"}, body[:snippet])
      assert_equal({privacyStatus: "private", selfDeclaredMadeForKids: true, containsSyntheticMedia: false}, body[:status])
      assert_equal({hasPaidProductPlacement: true}, body[:paidProductPlacementDetails])
    end

    it "carries the episode's own details and declarations" do
      podcast.made_for_kids = true
      episode.build_youtube_config(description: "Watch this")
      episode.assign_attributes(made_for_kids: false, ai_content: true)

      body = meta.insert_body(privacy_status: "private")

      assert_equal "The Title", body[:snippet][:title]
      assert_equal "Watch this", body[:snippet][:description]
      assert_equal({privacyStatus: "private", selfDeclaredMadeForKids: false, containsSyntheticMedia: true}, body[:status])
    end

    it "has the category chosen for the episode over its feed's" do
      config.update!(category_id: "22")
      digest = meta.digest

      episode.build_youtube_config(category_id: "24")
      own = Youtube::Metadata.new(episode, feed)

      assert_equal "24", own.insert_body(privacy_status: "private")[:snippet][:categoryId]
      refute_equal digest, own.digest
    end

    it "leaves the category to youtube when none is chosen" do
      refute meta.insert_body(privacy_status: "public")[:snippet].key?(:categoryId)
    end
  end

  describe "updating a video" do
    let(:current) do
      {
        "id" => "vid1",
        "snippet" => {"title" => "Old", "categoryId" => "22", "defaultLanguage" => "en", "channelId" => "UC1", "thumbnails" => {}},
        "status" => {"uploadStatus" => "processed", "privacyStatus" => "private", "embeddable" => false, "license" => "creativeCommon", "publicStatsViewable" => true}
      }
    end

    before { config }

    it "keeps what feeder does not manage" do
      body = meta.update_body(current, privacy_status: "public")

      assert_equal %w[id snippet status paidProductPlacementDetails], body.keys
      assert_equal "vid1", body["id"]
      assert_equal({"categoryId" => "22", "defaultLanguage" => "en", "title" => "The Title", "description" => "Hello there", "tags" => ["Comedy"]}, body["snippet"])
      assert_equal "public", body["status"]["privacyStatus"]
      assert_equal false, body["status"]["embeddable"]
      assert_equal "creativeCommon", body["status"]["license"]
      assert_equal true, body["status"]["publicStatsViewable"]
      refute body["status"].key?("uploadStatus")
      assert_equal({"hasPaidProductPlacement" => false}, body["paidProductPlacementDetails"])
    end

    it "sets the feed's category over the one on youtube" do
      config.update!(category_id: "24")

      assert_equal "24", meta.update_body(current, privacy_status: "public").dig("snippet", "categoryId")
    end

    it "changes only the status part for a privacy change" do
      podcast.made_for_kids = true

      body = meta.status_body(current, privacy_status: "unlisted")

      assert_equal %w[id status], body.keys
      assert_equal "unlisted", body["status"]["privacyStatus"]
      assert_equal true, body["status"]["selfDeclaredMadeForKids"]
      assert_equal false, body["status"]["containsSyntheticMedia"]
      assert_equal false, body["status"]["embeddable"]
    end
  end
end
