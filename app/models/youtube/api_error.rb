# frozen_string_literal: true

module Youtube
  # A failed YouTube Data API call, with the reason YouTube gave for it.
  class ApiError < StandardError
    attr_reader :status, :reason

    def self.from(error)
      new(error.message, status: error.status_code, reason: reason_from(error.body))
    end

    # For a response to a request made without Google's client
    def self.from_response(status, body)
      new(error_from(body)["message"] || "YouTube returned #{status}", status: status, reason: reason_from(body))
    end

    # The first "reason" in the error response, e.g. "quotaExceeded"
    def self.reason_from(body)
      error_from(body).dig("errors", 0, "reason")
    end

    def self.error_from(body)
      json = JSON.parse(body.to_s)
      error = json["error"] if json.is_a?(Hash)
      error.is_a?(Hash) ? error : {}
    rescue JSON::ParserError
      {}
    end
    private_class_method :error_from

    def initialize(message, status: nil, reason: nil)
      super(message)
      @status = status
      @reason = reason
    end

    # The message, led by YouTube's reason when it has one
    def description
      (reason.blank? || message.start_with?(reason)) ? message : "#{reason}: #{message}"
    end

    def unauthorized?
      status == 401
    end

    def not_found?
      status == 404
    end

    # The project's quota is used up, until it resets
    def quota?
      reason == "quotaExceeded"
    end

    # Too many requests in a short time
    def rate_limited?
      status == 429 || reason == "rateLimitExceeded"
    end

    # Worth trying again later, unchanged
    def retryable?
      rate_limited? || status.to_i >= 500
    end
  end
end
