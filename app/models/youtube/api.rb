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
    VIDEO_PARTS = "snippet,status,processingDetails"
    VIDEOS_PER_REQUEST = 50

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

    # YouTube's video resources by id. One it doesn't return is gone.
    def videos(ids)
      ids.each_slice(VIDEOS_PER_REQUEST).flat_map do |batch|
        json = request { service.list_videos(VIDEO_PARTS, id: batch.join(","), options: {skip_deserialization: true}) }
        JSON.parse(json)["items"] || []
      end.index_by { |item| item["id"] }
    end

    # Replaces every writable property of each part in the resource
    def update_video(resource)
      parts = resource.keys.map(&:to_s) - ["id"]
      options = {skip_serialization: true, skip_deserialization: true}
      JSON.parse(request { service.update_video(parts.join(","), resource.to_json, options: options) })
    end

    # Sets the image a video shows, in place of a frame YouTube picked
    def set_thumbnail(video_id, image, content_type:)
      request { service.set_thumbnail(video_id, upload_source: StringIO.new(image), content_type: content_type) }
    end

    def add_to_playlist(playlist_id, video_id)
      resource_id = Google::Apis::YoutubeV3::ResourceId.new(kind: "youtube#video", video_id: video_id)
      snippet = Google::Apis::YoutubeV3::PlaylistItemSnippet.new(playlist_id: playlist_id, resource_id: resource_id)
      item = Google::Apis::YoutubeV3::PlaylistItem.new(snippet: snippet)
      request { service.insert_playlist_item("snippet", item) }.id
    end

    def playlist_item_id(playlist_id, video_id)
      res = request { service.list_playlist_items("id", playlist_id: playlist_id, video_id: video_id, max_results: 1) }
      Array(res.items).first&.id
    end

    def remove_from_playlist(playlist_item_id)
      request { service.delete_playlist_item(playlist_item_id) }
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
