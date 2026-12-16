# frozen_string_literal: true

module Youtube
  # A failed YouTube Data API call, with the reason YouTube gave for it.
  class ApiError < StandardError
    attr_reader :status, :reason

    def self.from(error)
      new(error.message, status: error.status_code, reason: reason_from(error.body))
    end

    # The first "reason" in the error response, e.g. "quotaExceeded"
    def self.reason_from(body)
      json = JSON.parse(body.to_s)
      json.dig("error", "errors", 0, "reason") if json.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def initialize(message, status: nil, reason: nil)
      super(message)
      @status = status
      @reason = reason
    end

    def unauthorized?
      status == 401
    end

    def not_found?
      status == 404
    end

    def quota?
      reason == "quotaExceeded"
    end
  end
end
