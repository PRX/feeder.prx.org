require "test_helper"

describe Youtube::Config do
  let(:feed) { create(:podcast).default_feed }

  it "needs no choices until publishing is enabled" do
    assert Youtube::Config.new(feed: feed).valid?
  end

  it "requires the privacy choices to publish" do
    config = Youtube::Config.new(feed: feed, publish_enabled: true)

    refute config.valid?
    assert_includes config.errors.details[:privacy_status], {error: :blank}
    assert_includes config.errors.details[:on_unpublish], {error: :blank}

    config.assign_attributes(privacy_status: "unlisted", on_unpublish: "leave")
    assert config.valid?
  end

  it "rejects unknown choices" do
    config = Youtube::Config.new(feed: feed, privacy_status: "secret", on_unpublish: "delete", on_media_change: "ignore")

    refute config.valid?
    assert_equal %i[on_media_change on_unpublish privacy_status], config.errors.attribute_names.sort
  end

  it "flags replaced media by default" do
    assert Youtube::Config.new.on_media_change_flag?
  end

  describe "publish_after" do
    it "is not set while publishing is off" do
      config = create(:youtube_config, feed: feed, publish_enabled: false)

      assert_nil config.publish_after
    end

    it "starts when publishing is enabled" do
      freeze_time do
        config = create(:youtube_config, feed: feed)

        assert_equal Time.current, config.publish_after
      end
    end

    it "keeps its start across other changes" do
      config = create(:youtube_config, feed: feed)
      started = config.publish_after

      travel 1.day do
        config.update!(privacy_status: "private")
      end

      assert_equal started, config.reload.publish_after
    end

    it "starts again when publishing is turned back on" do
      config = create(:youtube_config, feed: feed)
      config.update!(publish_enabled: false)

      travel 1.day do
        config.update!(publish_enabled: true)

        assert_in_delta Time.current, config.reload.publish_after, 1.second
      end
    end
  end
end
