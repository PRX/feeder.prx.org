require "test_helper"

describe Youtube::Api do
  let(:api) { Youtube::Api.new(access_token: "access-1") }
  let(:channels_url) { "https://youtube.googleapis.com/youtube/v3/channels" }
  let(:json) { {"Content-Type" => "application/json"} }

  describe "#my_channels" do
    it "lists the channels of the token" do
      body = {
        items: [{
          id: "UC123",
          snippet: {title: "My Channel"},
          status: {longUploadsStatus: "allowed"}
        }]
      }
      req = stub_request(:get, channels_url)
        .with(query: {mine: "true", part: "snippet,status"}, headers: {"Authorization" => "Bearer access-1"})
        .to_return(status: 200, body: body.to_json, headers: {"Content-Type" => "application/json"})

      channels = api.my_channels

      assert_requested req
      assert_equal 1, channels.size
      assert_equal "UC123", channels.first.id
      assert_equal "My Channel", channels.first.title
      assert_equal "allowed", channels.first.long_uploads_status
    end

    it "returns nothing for an account without a channel" do
      stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: []}.to_json, headers: {"Content-Type" => "application/json"})

      assert_empty api.my_channels
    end

    it "raises api errors with youtube's reason" do
      body = {error: {code: 403, message: "Quota exceeded", errors: [{domain: "youtube.quota", reason: "quotaExceeded", message: "Quota exceeded"}]}}
      stub_request(:get, channels_url).with(query: hash_including(mine: "true"))
        .to_return(status: 403, body: body.to_json, headers: {"Content-Type" => "application/json"})

      err = assert_raises(Youtube::ApiError) { api.my_channels }

      assert_equal 403, err.status
      assert_equal "quotaExceeded", err.reason
      assert err.quota?
      refute err.unauthorized?
    end

    it "raises api errors for rejected tokens" do
      stub_request(:get, channels_url).with(query: hash_including(mine: "true")).to_return(status: 401, body: "")

      err = assert_raises(Youtube::ApiError) { api.my_channels }

      assert err.unauthorized?
      assert_nil err.reason
    end
  end

  describe "playlists" do
    let(:playlists_url) { "https://youtube.googleapis.com/youtube/v3/playlists" }

    def playlist(id, title, podcast_status: nil)
      {id: id, snippet: {title: title, channelId: "UC123"}, status: {privacyStatus: "public", podcastStatus: podcast_status}.compact}
    end

    it "lists every page of the token's playlists" do
      first = stub_request(:get, playlists_url)
        .with(query: {mine: "true", part: "snippet,status", maxResults: "50"})
        .to_return(status: 200, body: {items: [playlist("PL1", "Show", podcast_status: "enabled")], nextPageToken: "page-2"}.to_json, headers: json)
      second = stub_request(:get, playlists_url)
        .with(query: {mine: "true", part: "snippet,status", maxResults: "50", pageToken: "page-2"})
        .to_return(status: 200, body: {items: [playlist("PL2", "Extras")]}.to_json, headers: json)

      playlists = api.my_playlists

      assert_requested first
      assert_requested second
      assert_equal %w[PL1 PL2], playlists.map(&:id)
      assert_equal %w[Show Extras], playlists.map(&:title)
      assert_equal [true, false], playlists.map(&:podcast)
      assert_equal "UC123", playlists.first.channel_id
    end

    it "stops paging through a very long list" do
      req = stub_request(:get, playlists_url).with(query: hash_including(mine: "true"))
        .to_return(status: 200, body: {items: [playlist("PL1", "Show")], nextPageToken: "more"}.to_json, headers: json)

      api.my_playlists

      assert_requested req, times: Youtube::Api::MAX_PLAYLIST_PAGES
    end

    it "finds a playlist by id" do
      stub_request(:get, playlists_url).with(query: {id: "PL1", part: "snippet,status"})
        .to_return(status: 200, body: {items: [playlist("PL1", "Show")]}.to_json, headers: json)
      stub_request(:get, playlists_url).with(query: {id: "PLgone", part: "snippet,status"})
        .to_return(status: 200, body: {items: []}.to_json, headers: json)

      assert_equal "Show", api.playlist("PL1").title
      assert_nil api.playlist("PLgone")
    end
  end

  describe "videos" do
    let(:videos_url) { "https://youtube.googleapis.com/youtube/v3/videos" }

    it "reads videos by id, as youtube's own json" do
      items = [{id: "a", status: {uploadStatus: "processed", privacyStatus: "private"}}, {id: "c", status: {uploadStatus: "uploaded"}}]
      req = stub_request(:get, videos_url).with(query: {part: "snippet,status,processingDetails", id: "a,b,c"})
        .to_return(status: 200, body: {items: items}.to_json, headers: json)

      videos = api.videos(%w[a b c])

      assert_requested req
      assert_equal %w[a c], videos.keys
      assert_equal "processed", videos["a"].dig("status", "uploadStatus")
      assert_nil videos["b"]
    end

    it "asks for many videos a page at a time" do
      ids = (1..60).map { |n| "v#{n}" }
      first = stub_request(:get, videos_url).with(query: hash_including(id: ids.first(50).join(",")))
        .to_return(status: 200, body: {items: [{id: "v1"}]}.to_json, headers: json)
      second = stub_request(:get, videos_url).with(query: hash_including(id: ids.last(10).join(",")))
        .to_return(status: 200, body: {items: [{id: "v60"}]}.to_json, headers: json)

      videos = api.videos(ids)

      assert_requested first
      assert_requested second
      assert_equal %w[v1 v60], videos.keys
    end

    it "updates the parts of a video that it is given" do
      resource = {"id" => "a", "status" => {"privacyStatus" => "public", "embeddable" => true}}
      req = stub_request(:put, videos_url)
        .with(query: {part: "status"}, body: resource.to_json, headers: {"Content-Type" => "application/json", "Authorization" => "Bearer access-1"})
        .to_return(status: 200, body: resource.to_json, headers: json)

      updated = api.update_video(resource)

      assert_requested req
      assert_equal "public", updated.dig("status", "privacyStatus")
    end

    it "raises youtube's reason when an update is refused" do
      body = {error: {code: 403, message: "Not allowed", errors: [{reason: "forbiddenPrivacySetting"}]}}
      stub_request(:put, videos_url).with(query: hash_including({})).to_return(status: 403, body: body.to_json, headers: json)

      err = assert_raises(Youtube::ApiError) { api.update_video({"id" => "a", "status" => {}}) }

      assert_equal "forbiddenPrivacySetting", err.reason
      assert_equal "forbiddenPrivacySetting: Not allowed", err.description
      refute err.retryable?
    end
  end

  describe "#set_thumbnail" do
    let(:thumbnails_url) { "https://youtube.googleapis.com/upload/youtube/v3/thumbnails/set" }
    let(:session_url) { "https://youtube.googleapis.com/upload/session-1" }

    it "uploads the image for the video" do
      start = stub_request(:post, thumbnails_url)
        .with(query: {videoId: "vid1"}, headers: {"Authorization" => "Bearer access-1", "X-Goog-Upload-Header-Content-Type" => "image/png"})
        .to_return(status: 200, headers: {"X-Goog-Upload-Status" => "active", "X-Goog-Upload-URL" => session_url})
      upload = stub_request(:post, session_url).with(body: "the image", headers: {"Content-Type" => "image/png"})
        .to_return(status: 200, body: {items: [{}]}.to_json, headers: json.merge("X-Goog-Upload-Status" => "final"))

      api.set_thumbnail("vid1", "the image", content_type: "image/png")

      assert_requested start
      assert_requested upload
    end

    it "raises youtube's reason when the image is refused" do
      body = {error: {code: 403, message: "The thumbnail can't be set for the specified video.", errors: [{reason: "forbidden"}]}}
      stub_request(:post, thumbnails_url).with(query: {videoId: "vid1"}).to_return(status: 403, body: body.to_json, headers: json)

      err = assert_raises(Youtube::ApiError) { api.set_thumbnail("vid1", "the image", content_type: "image/png") }

      assert_equal "forbidden", err.reason
      assert_equal 403, err.status
    end
  end

  describe "playlist items" do
    let(:items_url) { "https://youtube.googleapis.com/youtube/v3/playlistItems" }

    it "adds a video to a playlist" do
      body = {snippet: {playlistId: "PL1", resourceId: {kind: "youtube#video", videoId: "vid1"}}}
      req = stub_request(:post, items_url).with(query: {part: "snippet"}, body: body.to_json)
        .to_return(status: 200, body: {id: "item-1"}.to_json, headers: json)

      assert_equal "item-1", api.add_to_playlist("PL1", "vid1")
      assert_requested req
    end

    it "finds a video's place in a playlist" do
      stub_request(:get, items_url).with(query: {part: "id", playlistId: "PL1", videoId: "vid1", maxResults: "1"})
        .to_return(status: 200, body: {items: [{id: "item-1"}]}.to_json, headers: json)
      stub_request(:get, items_url).with(query: {part: "id", playlistId: "PL1", videoId: "vid2", maxResults: "1"})
        .to_return(status: 200, body: {items: []}.to_json, headers: json)

      assert_equal "item-1", api.playlist_item_id("PL1", "vid1")
      assert_nil api.playlist_item_id("PL1", "vid2")
    end

    it "removes a video from a playlist" do
      req = stub_request(:delete, items_url).with(query: {id: "item-1"}).to_return(status: 204, body: "")

      api.remove_from_playlist("item-1")

      assert_requested req
    end
  end

  describe "#video_categories" do
    it "lists the categories a video can be given" do
      items = [
        {id: "22", snippet: {title: "People & Blogs", assignable: true}},
        {id: "30", snippet: {title: "Movies", assignable: false}}
      ]
      stub_request(:get, "https://youtube.googleapis.com/youtube/v3/videoCategories")
        .with(query: {part: "snippet", regionCode: "US"})
        .to_return(status: 200, body: {items: items}.to_json, headers: json)

      categories = api.video_categories

      assert_equal [["22", "People & Blogs"]], categories.map { |category| [category.id, category.title] }
    end
  end
end
