# frozen_string_literal: true

require "google/apis/youtube_v3"

module Youtube
  # The YouTube Data API calls feeder makes, for one access token.
  class Api
    Channel = Struct.new(:id, :title, :long_uploads_status, keyword_init: true)

    attr_reader :access_token

    def initialize(access_token:)
      @access_token = access_token
    end

    # The channels of the Google account that granted the token
    def my_channels
      res = request { service.list_channels("snippet,status", mine: true) }
      Array(res.items).map do |item|
        Channel.new(id: item.id, title: item.snippet&.title, long_uploads_status: item.status&.long_uploads_status)
      end
    end

    private

    def service
      @service ||= Google::Apis::YoutubeV3::YouTubeService.new.tap do |service|
        service.authorization = access_token
        service.client_options.application_name = "PRX Feeder"
        service.client_options.application_version = Feeder::VERSION
        service.client_options.open_timeout_sec = 10
        service.client_options.read_timeout_sec = 60
      end
    end

    def request
      yield
    rescue Google::Apis::Error => err
      raise ApiError.from(err)
    end
  end
end
