require "test_helper"

describe Youtube do
  def in_production(&block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production"), &block)
  end

  it "is enabled for every podcast outside of production" do
    assert Youtube.enabled_for?(1234)
  end

  it "is only enabled for pilot podcasts in production" do
    in_production do
      refute Youtube.enabled_for?(1234)

      Youtube.stub(:pilot_podcast_ids, [1234]) do
        assert Youtube.enabled_for?(1234)
        refute Youtube.enabled_for?(5678)
      end
    end
  end

  it "is disabled without a google oauth client" do
    old_id, ENV["YOUTUBE_CLIENT_ID"] = ENV["YOUTUBE_CLIENT_ID"], ""
    refute Youtube.enabled_for?(1234)
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = old_id
  end
end
