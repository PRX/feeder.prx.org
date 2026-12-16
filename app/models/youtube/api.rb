# frozen_string_literal: true

require "google/apis/youtube_v3"

module Youtube
  # The YouTube Data API calls feeder makes, for one access token.
  class Api
    Channel = Struct.new(:id, :title, :long_uploads_status, keyword_init: true)
    Playlist = Struct.new(:id, :title, :channel_id, :podcast, keyword_init: true)
    Category = Struct.new(:id, :title, keyword_init: true)

    # 50 playlists to a page
    MAX_PLAYLIST_PAGES = 4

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

    def my_playlists
      playlists = []
      page_token = nil

      MAX_PLAYLIST_PAGES.times do
        res = request { service.list_playlists("snippet,status", mine: true, max_results: 50, page_token: page_token) }
        playlists.concat(Array(res.items).map { |item| build_playlist(item) })
        page_token = res.next_page_token
        break if page_token.blank?
      end

      playlists
    end

    def playlist(id)
      res = request { service.list_playlists("snippet,status", id: id) }
      item = Array(res.items).first
      build_playlist(item) if item
    end

    # The categories a video can be given, which vary a little by country
    def video_categories(region_code: "US")
      res = request { service.list_video_categories("snippet", region_code: region_code) }
      Array(res.items).filter_map do |item|
        Category.new(id: item.id, title: item.snippet.title) if item.snippet&.assignable
      end
    end

    private

    # YouTube shows a playlist as a podcast when its podcast status is enabled
    def build_playlist(item)
      Playlist.new(
        id: item.id,
        title: item.snippet&.title,
        channel_id: item.snippet&.channel_id,
        podcast: item.status&.podcast_status == "enabled"
      )
    end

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
