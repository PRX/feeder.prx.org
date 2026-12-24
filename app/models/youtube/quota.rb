# frozen_string_literal: true

module Youtube
  # Google's quotas belong to the API project, so every podcast shares them.
  # Once one is used up, nothing that needs it is tried until it resets.
  module Quota
    # Uploads have their own quota, apart from every other API call
    BUCKETS = %i[uploads queries].freeze
    RESET_ZONE = "Pacific Time (US & Canada)"

    def self.exhausted?(bucket)
      exhausted_until(bucket).present?
    end

    def self.exhausted_until(bucket)
      time = Rails.cache.read(key(bucket))
      time if time&.future?
    end

    def self.exhaust!(bucket)
      next_reset.tap { |time| Rails.cache.write(key(bucket), time, expires_at: time) }
    end

    # Daily quotas reset at midnight Pacific time
    def self.next_reset
      Time.current.in_time_zone(RESET_ZONE).tomorrow.beginning_of_day
    end

    def self.key(bucket)
      raise ArgumentError, "unknown quota: #{bucket.inspect}" unless BUCKETS.include?(bucket)

      "youtube/quota/#{bucket}"
    end
    private_class_method :key
  end
end
