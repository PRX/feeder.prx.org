require "test_helper"

class Youtube::QuotaTest < ActiveSupport::TestCase
  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  it "is available until it is used up" do
    with_cache do
      refute Youtube::Quota.exhausted?(:uploads)
      assert_nil Youtube::Quota.exhausted_until(:uploads)
    end
  end

  it "stays used up until midnight pacific time" do
    with_cache do
      travel_to Time.utc(2026, 12, 16, 20, 0) do
        resets = Youtube::Quota.exhaust!(:uploads)

        assert_equal Time.utc(2026, 12, 17, 8, 0), resets
        assert Youtube::Quota.exhausted?(:uploads)
        assert_equal resets, Youtube::Quota.exhausted_until(:uploads)
        refute Youtube::Quota.exhausted?(:queries)
      end

      travel_to Time.utc(2026, 12, 17, 8, 1) do
        refute Youtube::Quota.exhausted?(:uploads)
      end
    end
  end

  it "resets with daylight saving time" do
    travel_to Time.utc(2026, 7, 1, 20, 0) do
      assert_equal Time.utc(2026, 7, 2, 7, 0), Youtube::Quota.next_reset
    end
  end

  it "only knows google's quotas" do
    assert_raises(ArgumentError) { Youtube::Quota.exhausted?(:other) }
  end
end
