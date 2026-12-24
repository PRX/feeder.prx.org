require "test_helper"

describe Feeds::MegaphoneFeed do
  let(:podcast) { create(:podcast, default_feed: default_feed) }
  let(:default_feed) { build(:default_feed, audio_format: nil) }
  let(:megaphone_feed) { build(:megaphone_feed, podcast: podcast) }

  it "sets the audio format to the default" do
    mf = Feeds::MegaphoneFeed.new(podcast: podcast)
    assert_equal mf.audio_format, Feeds::MegaphoneFeed::DEFAULT_AUDIO_FORMAT
    assert_equal [:megaphone], mf.integration_types
  end

  it "validates audio format must be mp3" do
    mf = build(:megaphone_feed, podcast: podcast, audio_format: {f: "flac", b: 16, c: 2, s: 44100})
    assert_equal mf.audio_format[:f], "flac"
    refute mf.valid?
    assert_includes mf.errors[:audio_format], "must be mp3"
  end

  it "marks the Megaphone delivery status as not delivered" do
    episode = create(:episode, podcast: podcast)
    create(:megaphone_episode_delivery_status, episode: episode, delivered: true, uploaded: true)

    megaphone_feed.mark_as_not_delivered!(episode)

    status = Megaphone::EpisodeDeliveryStatus.current(episode)
    refute status.delivered?
    refute status.uploaded?
  end

  it "builds the Megaphone publisher with the heartbeat" do
    publisher = Minitest::Mock.new
    publisher.expect(:publish!, :published)
    heartbeat_lambda = -> {}
    build = ->(feed, heartbeat:) {
      assert_equal megaphone_feed, feed
      assert_same heartbeat_lambda, heartbeat
      publisher
    }

    megaphone_feed.stub(:publish_integration?, true) do
      Megaphone::Publisher.stub(:new, build) do
        assert_equal :published, megaphone_feed.publish_integration!(:megaphone, heartbeat: heartbeat_lambda)
      end
    end

    publisher.verify
  end
  
  describe "#advertising_tag_options" do
    let(:tags_url) { "https://cms.megaphone.fm/api/organizations/this-is-an-organization-id/tags" }
    # in practice, labels and values seem to match, but for testing, easier if they don't
    let(:tags) { [{label: "Tag 1", value: "tag_1"}, {label: "Tag 2", value: "tag_2"}] }

    it "returns the organization tags" do
      megaphone_feed.save!
      stub_request(:get, tags_url).to_return(status: 200, body: {items: tags}.to_json)

      assert_equal [["Tag 1", "tag_1"], ["Tag 2", "tag_2"]], megaphone_feed.advertising_tag_options
    end

    it "does not call the api for a new feed" do
      assert_equal [], megaphone_feed.advertising_tag_options
      assert_not_requested :get, tags_url
    end

    it "does not call the api with an invalid config" do
      megaphone_feed.save!
      megaphone_feed.config.token = nil

      assert_equal [], megaphone_feed.advertising_tag_options
      assert_not_requested :get, tags_url
    end

    it "logs and returns no options when the api returns an error" do
      megaphone_feed.save!
      stub_request(:get, tags_url).to_return(status: 500, body: "")

      logged = []
      Rails.logger.stub(:error, ->(msg, data) { logged << [msg, data] }) do
        assert_equal [], megaphone_feed.advertising_tag_options
      end

      assert_equal 1, logged.size
      assert_includes logged[0][0], megaphone_feed.id.to_s
      assert_instance_of Faraday::ServerError, logged[0][1][:error]
    end

    it "falls back to the saved tags when the api fails" do
      megaphone_feed.config.advertising_tags = ["City Chronicle ", "Total City"]
      megaphone_feed.save!
      stub_request(:get, tags_url).to_timeout

      expected = [["City Chronicle ", "City Chronicle "], ["Total City", "Total City"]]
      assert_equal expected, megaphone_feed.advertising_tag_options
    end

    it "returns no options when the api times out" do
      megaphone_feed.save!
      stub_request(:get, tags_url).to_timeout

      assert_equal [], megaphone_feed.advertising_tag_options
      assert_requested :get, tags_url
    end

    it "returns no options when the api response is not json" do
      megaphone_feed.save!
      stub_request(:get, tags_url).to_return(status: 200, body: "<html><body>Down for maintenance</body></html>")

      assert_equal [], megaphone_feed.advertising_tag_options
      assert_requested :get, tags_url
    end
  end
end
