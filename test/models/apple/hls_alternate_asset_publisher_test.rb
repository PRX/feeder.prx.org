require "test_helper"

module Apple
  describe HlsAlternateAssetPublisher do
    let(:api_base) { "https://aardvark.prx.org" }
    let(:podcast) do
      podcast = create(:podcast)
      podcast.update!(apple_key: create(:apple_key, account_id: podcast.account_id))
      podcast
    end
    let(:feed) { create(:public_feed, podcast: podcast) }
    let(:show_feed_binding) { create(:apple_show_feed_binding, feed: feed, apple_show_id: "show-1") }
    let(:episode) { hls_episode("https://dovetail.test/ep1.m3u8") }

    def hls_episode(url, eligible: true)
      episode = create(:episode, podcast: podcast)
      episode.define_singleton_method(:hls_eligible_for_apple?) { eligible }
      episode.define_singleton_method(:apple_hls_master_url) { |feed:| url if eligible }
      episode
    end

    def collection(data)
      {status: 200, body: {data: data, links: {self: "#{api_base}/x"}}.to_json}
    end

    def stub_apple_episodes(data)
      stub_request(:get, "#{api_base}/shows/show-1/episodes").to_return(collection(data))
    end

    def stub_staged_assets(data)
      stub_request(:get, "#{api_base}/shows/show-1/stagedAlternateAssets").to_return(collection(data))
    end

    def apple_episode_json(guid, url: nil, id: "ep-1", kind: HlsAlternateAsset::CONTENT_KIND, mime_type: HlsAlternateAsset::MIME_TYPE)
      attributes = {"guid" => guid, "alternateAssetContentUrl" => url}
      if url
        attributes["alternateAssetContentKind"] = kind
        attributes["alternateAssetMimeType"] = mime_type
      end
      {"id" => id, "type" => "episodes", "attributes" => attributes}
    end

    def staged_json(guid, url, id: "staged-1")
      attributes = {"guid" => guid, "alternateAssetContentUrl" => url, "alternateAssetContentKind" => HlsAlternateAsset::CONTENT_KIND, "alternateAssetMimeType" => HlsAlternateAsset::MIME_TYPE}
      {"id" => id, "type" => "stagedAlternateAssets", "attributes" => attributes}
    end

    def publish(*episodes)
      HlsAlternateAssetPublisher.publish!(show_feed_binding: show_feed_binding, episodes: episodes)
    end

    def mirror(episode, guid: episode.item_guid)
      HlsAlternateAsset.find_by(apple_show_id: "show-1", feeder_guid: guid)
    end

    it "makes no Apple requests without an eligible episode" do
      assert_equal [], publish(hls_episode("https://dovetail.test/x.m3u8", eligible: false))
      assert_not_requested :any, /#{api_base}/
    end

    it "stages an episode Apple has not seen" do
      stub_apple_episodes([])
      stub_staged_assets([])
      create_stub = stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .with { |req|
          data = JSON.parse(req.body)["data"]
          data["attributes"] == {
            "alternateAssetContentUrl" => "https://dovetail.test/ep1.m3u8",
            "alternateAssetContentKind" => "VIDEO",
            "alternateAssetMimeType" => "application/vnd.apple.mpegurl",
            "guid" => episode.item_guid
          } && data.dig("relationships", "show", "data") == {"type" => "shows", "id" => "show-1"}
        }
        .to_return(status: 201, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")}.to_json)

      publish(episode)

      assert_requested create_stub
      asset = mirror(episode)
      assert asset.staged?
      assert_equal "staged-1", asset.staged_alternate_asset_id
      assert_equal "https://dovetail.test/ep1.m3u8", asset.content_url
    end

    it "patches a linked episode whose URL differs without reading staged assets" do
      stub_apple_episodes([apple_episode_json(episode.item_guid, url: "https://dovetail.test/old.m3u8")])
      staged_stub = stub_staged_assets([])
      patch_stub = stub_request(:patch, "#{api_base}/episodes/ep-1")
        .with { |req| JSON.parse(req.body).dig("data", "attributes", "alternateAssetContentUrl") == "https://dovetail.test/ep1.m3u8" }
        .to_return(status: 200, body: {data: apple_episode_json(episode.item_guid, url: "https://dovetail.test/ep1.m3u8")}.to_json)

      publish(episode)

      assert_requested patch_stub
      assert_not_requested staged_stub
      asset = mirror(episode)
      assert asset.linked?
      assert_equal "ep-1", asset.apple_episode_id
      assert_equal "https://dovetail.test/ep1.m3u8", asset.content_url
      assert_equal 0, SyncLog.apple.episodes.count
    end

    it "patches a linked episode whose URL matches but content kind or MIME type differs" do
      stub_apple_episodes([apple_episode_json(episode.item_guid, url: "https://dovetail.test/ep1.m3u8", kind: nil, mime_type: "audio/mpeg")])
      patch_stub = stub_request(:patch, "#{api_base}/episodes/ep-1")
        .with { |req|
          JSON.parse(req.body).dig("data", "attributes") == {
            "alternateAssetContentUrl" => "https://dovetail.test/ep1.m3u8",
            "alternateAssetContentKind" => HlsAlternateAsset::CONTENT_KIND,
            "alternateAssetMimeType" => HlsAlternateAsset::MIME_TYPE
          }
        }
        .to_return(status: 200, body: {data: apple_episode_json(episode.item_guid, url: "https://dovetail.test/ep1.m3u8")}.to_json)

      publish(episode)

      assert_requested patch_stub
      assert mirror(episode).linked?
    end

    it "logs and skips an archived linked episode" do
      archived = apple_episode_json(episode.item_guid, url: "https://dovetail.test/old.m3u8")
      archived["attributes"]["publishingState"] = "ARCHIVED"
      stub_apple_episodes([archived])

      logs = capture_json_logs { publish(episode) }

      assert_not_requested :patch, /#{api_base}/
      assert mirror(episode).error?
      assert_match(/outdated/, mirror(episode).last_error)
      assert_equal "https://dovetail.test/old.m3u8", mirror(episode).content_url
      log = logs.find { |line| line["msg"] == "Apple HLS linked episode is archived, skipping" }
      assert_equal "ep-1", log["apple_episode_id"]
      assert_equal 50, log["level"]
    end

    it "only records a linked episode whose alternate asset matches" do
      stub_apple_episodes([apple_episode_json(episode.item_guid, url: "https://dovetail.test/ep1.m3u8")])

      publish(episode)

      assert_not_requested :patch, /#{api_base}/
      assert mirror(episode).linked?
      assert_equal "ep-1", mirror(episode).apple_episode_id
      assert_equal 0, SyncLog.apple.episodes.count
    end

    it "patches a staged asset whose URL differs" do
      stub_apple_episodes([])
      stub_staged_assets([staged_json(episode.item_guid, "https://dovetail.test/old.m3u8")])
      patch_stub = stub_request(:patch, "#{api_base}/stagedAlternateAssets/staged-1")
        .with { |req| JSON.parse(req.body).dig("data", "attributes") == {"alternateAssetContentUrl" => "https://dovetail.test/ep1.m3u8"} }
        .to_return(status: 200, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")}.to_json)

      publish(episode)

      assert_requested patch_stub
      assert_not_requested :post, /#{api_base}/
      assert_equal "https://dovetail.test/ep1.m3u8", mirror(episode).content_url
    end

    it "re-stages an expired staged asset" do
      create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
        staged_alternate_asset_id: "staged-old")
      stub_apple_episodes([])
      stub_staged_assets([])
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .to_return(status: 201, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8", id: "staged-new")}.to_json)

      logs = capture_json_logs { publish(episode) }

      asset = mirror(episode)
      assert asset.staged?
      assert_equal "staged-new", asset.staged_alternate_asset_id
      assert_equal 1, HlsAlternateAsset.count
      log = logs.find { |line| line["msg"] == "Apple HLS staged asset expired, re-staging" }
      assert_equal "staged-old", log["staged_alternate_asset_id"]
    end

    it "logs and re-stages a vanished linked episode" do
      create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
        status: :linked, apple_episode_id: "ep-old")
      stub_apple_episodes([])
      stub_staged_assets([])
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .to_return(status: 201, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")}.to_json)

      logs = capture_json_logs { publish(episode) }

      assert mirror(episode).staged?
      log = logs.find { |line| line["msg"] == "Apple HLS linked episode vanished, re-staging" }
      assert_equal "ep-old", log["apple_episode_id"]
    end

    it "logs and re-stages an asset in error" do
      create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
        status: :error, last_error: "Apple API Error")
      stub_apple_episodes([])
      stub_staged_assets([])
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .to_return(status: 201, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")}.to_json)

      logs = capture_json_logs { publish(episode) }

      assert mirror(episode).staged?
      assert_nil mirror(episode).last_error
      log = logs.find { |line| line["msg"] == "Apple HLS asset in error, re-staging" }
      assert_equal "Apple API Error", log["last_error"]
      assert_equal 30, log["level"]
    end

    it "records a failed write and continues with the next episode" do
      other = hls_episode("https://dovetail.test/ep2.m3u8")
      stub_apple_episodes([])
      stub_staged_assets([])
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .with { |req| JSON.parse(req.body).dig("data", "attributes", "guid") == episode.item_guid }
        .to_return(status: 500, body: {errors: [{status: "500"}]}.to_json)
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .with { |req| JSON.parse(req.body).dig("data", "attributes", "guid") == other.item_guid }
        .to_return(status: 201, body: {data: staged_json(other.item_guid, "https://dovetail.test/ep2.m3u8", id: "staged-2")}.to_json)

      publish(episode, other)

      assert mirror(episode).error?
      assert mirror(episode).last_error.present?
      assert mirror(other).staged?
    end

    it "sends a failed create once" do
      stub_apple_episodes([])
      stub_staged_assets([])
      create_stub = stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .to_return(status: 500, body: {errors: [{status: "500"}]}.to_json)

      publish(episode)

      assert_requested create_stub, times: 1
      assert mirror(episode).error?
    end

    it "raises when a bulk read fails" do
      stub_request(:get, "#{api_base}/shows/show-1/episodes").to_return(status: 500, body: {errors: []}.to_json)

      assert_raises(Apple::ApiError) { publish(episode) }
      assert_nil mirror(episode)
    end

    it "matches on the feed-scoped RSS GUID" do
      feed.update!(unique_guids: true)
      guid = "#{episode.item_guid}_#{feed.id}"
      stub_apple_episodes([apple_episode_json(episode.item_guid, url: "https://dovetail.test/audio-only.m3u8")])
      stub_staged_assets([])
      create_stub = stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .with { |req| JSON.parse(req.body).dig("data", "attributes", "guid") == guid }
        .to_return(status: 201, body: {data: staged_json(guid, "https://dovetail.test/ep1.m3u8")}.to_json)

      publish(episode)

      assert_requested create_stub
      assert_not_requested :patch, /#{api_base}/
      assert mirror(episode, guid: guid).staged?
    end

    it "logs and re-stages an asset a poll marked expired" do
      create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
        status: :expired, staged_alternate_asset_id: "staged-old")
      stub_apple_episodes([])
      stub_staged_assets([])
      stub_request(:post, "#{api_base}/stagedAlternateAssets")
        .to_return(status: 201, body: {data: staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8", id: "staged-new")}.to_json)

      logs = capture_json_logs { publish(episode) }

      assert mirror(episode).staged?
      assert_equal "staged-new", mirror(episode).staged_alternate_asset_id
      assert logs.any? { |line| line["msg"] == "Apple HLS staged asset expired, re-staging" }
    end

    describe ".poll!" do
      def stub_filtered(resource, guid, data)
        stub_request(:get, "#{api_base}/shows/show-1/#{resource}?filter%5Bguid%5D=#{guid}").to_return(collection(data))
      end

      def stub_by_apple_id(apple_id, json = nil)
        response = json ? {status: 200, body: {data: json}.to_json} : {status: 404, body: {errors: []}.to_json}
        stub_request(:get, "#{api_base}/episodes/#{apple_id}?include=show").to_return(response)
      end

      def in_show(json, show_id = "show-1")
        json.merge("relationships" => {"show" => {"data" => {"type" => "shows", "id" => show_id}}})
      end

      let(:hls_config) { create(:apple_hls_config, show_feed_binding: show_feed_binding) }

      before do
        hls_config
        episode.update!(feeds: [podcast.default_feed, feed])
      end

      def poll(ep = episode)
        HlsAlternateAssetPublisher.poll!(ep, feed: feed.reload)
      end

      it "skips a show Apple has not enabled for video" do
        hls_config.update!(video_enabled_cache: false)

        assert_nil poll
        assert_not_requested :any, /#{api_base}/
      end

      it "skips an episode outside the feed's RSS" do
        episode.update!(published_at: nil)

        assert_nil poll
        assert_not_requested :any, /#{api_base}/
      end

      it "skips an ineligible episode with no row" do
        assert_nil poll(hls_episode(nil, eligible: false).tap { |ep| ep.update!(feeds: [podcast.default_feed, feed]) })
        assert_not_requested :any, /#{api_base}/
      end

      it "skips a recently checked row" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid, last_checked_at: 30.seconds.ago)

        assert_nil poll
        assert_not_requested :any, /#{api_base}/
      end

      it "records a linked episode" do
        stub_filtered("episodes", episode.item_guid, [apple_episode_json(episode.item_guid, url: "https://dovetail.test/ep1.m3u8")])

        asset = poll

        assert asset.linked?
        assert_equal "ep-1", asset.apple_episode_id
        assert_not_requested :get, /stagedAlternateAssets/
      end

      it "keeps a linked episode Apple joined by its own episode id" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :linked, apple_episode_id: episode.item_guid)
        stub_filtered("episodes", episode.item_guid, [])
        stub_by_apple_id(episode.item_guid, in_show(apple_episode_json("other-guid", id: episode.item_guid, url: "https://dovetail.test/ep1.m3u8")))

        asset = poll

        assert asset.linked?
        assert_equal episode.item_guid, asset.apple_episode_id
        assert_not_requested :get, /stagedAlternateAssets/
      end

      it "marks a linked-by-apple-id episode Apple no longer has as an error" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :linked, apple_episode_id: episode.item_guid)
        stub_filtered("episodes", episode.item_guid, [])
        stub_by_apple_id(episode.item_guid)
        stub_filtered("stagedAlternateAssets", episode.item_guid, [])

        assert poll.error?
      end

      it "ignores an episode found by apple id in another show" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :linked, apple_episode_id: episode.item_guid)
        stub_filtered("episodes", episode.item_guid, [])
        stub_by_apple_id(episode.item_guid, in_show(apple_episode_json("other-guid", id: episode.item_guid), "show-2"))
        stub_filtered("stagedAlternateAssets", episode.item_guid, [staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")])

        assert poll.staged?
      end

      it "records a staged asset" do
        stub_filtered("episodes", episode.item_guid, [])
        stub_filtered("stagedAlternateAssets", episode.item_guid, [staged_json(episode.item_guid, "https://dovetail.test/ep1.m3u8")])

        assert poll.staged?
      end

      it "marks a staged asset with an outdated URL as an error" do
        stub_filtered("episodes", episode.item_guid, [])
        stub_filtered("stagedAlternateAssets", episode.item_guid, [staged_json(episode.item_guid, "https://dovetail.test/old.m3u8")])

        asset = poll

        assert asset.error?
        assert_match(/outdated/, asset.last_error)
        assert_not_requested :patch, /#{api_base}/
      end

      it "marks a vanished staged asset expired and never stages" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid)
        stub_filtered("episodes", episode.item_guid, [])
        stub_filtered("stagedAlternateAssets", episode.item_guid, [])

        assert poll.expired?
        assert_not_requested :post, /#{api_base}/
      end

      it "marks a vanished linked episode as an error" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :linked, apple_episode_id: "ep-old")
        stub_filtered("episodes", episode.item_guid, [])
        stub_filtered("stagedAlternateAssets", episode.item_guid, [])

        assert poll.error?
      end

      it "keeps an error when Apple's linked episode has an outdated URL" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :error, apple_episode_id: "ep-1", last_error: "PATCH failed")
        stub_filtered("episodes", episode.item_guid, [apple_episode_json(episode.item_guid, url: "https://dovetail.test/old.m3u8")])

        asset = poll

        assert asset.error?
        assert_match(/outdated/, asset.last_error)
      end

      it "returns nil when Apple has neither resource and there is no row" do
        stub_filtered("episodes", episode.item_guid, [])
        stub_filtered("stagedAlternateAssets", episode.item_guid, [])

        assert_nil poll
        assert_nil mirror(episode)
      end

      it "leaves an episode Apple has without an alternate asset pending" do
        stub_filtered("episodes", episode.item_guid, [apple_episode_json(episode.item_guid)])

        assert_nil poll
        assert_nil mirror(episode)
        assert_not_requested :get, /stagedAlternateAssets/
      end

      it "marks a staged row whose Apple episode has no alternate asset as an error" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid)
        stub_filtered("episodes", episode.item_guid, [apple_episode_json(episode.item_guid)])

        asset = poll

        assert asset.error?
        assert_match(/without an alternate asset/, asset.last_error)
      end

      it "marks a linked row whose Apple episode lost its alternate asset as an error" do
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid,
          status: :linked, apple_episode_id: "ep-1")
        stub_filtered("episodes", episode.item_guid, [apple_episode_json(episode.item_guid)])

        asset = poll

        assert asset.error?
        assert_match(/without an alternate asset/, asset.last_error)
      end

      it "keeps a publish's result written while the poll read Apple" do
        asset = create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid, last_checked_at: 1.hour.ago)
        stub_request(:get, "#{api_base}/shows/show-1/episodes?filter%5Bguid%5D=#{episode.item_guid}").to_return do
          asset.update!(status: :linked, apple_episode_id: "ep-1", last_checked_at: Time.current)
          collection([])
        end
        stub_filtered("stagedAlternateAssets", episode.item_guid, [])

        assert poll.linked?
        assert mirror(episode).linked?
      end

      it "looks up the feed-scoped RSS GUID" do
        feed.update!(unique_guids: true)
        guid = "#{episode.item_guid}_#{feed.id}"
        stub_filtered("episodes", guid, [apple_episode_json(guid, url: "https://dovetail.test/ep1.m3u8")])

        assert poll.linked?
        assert mirror(episode, guid: guid)
      end
    end

    def video_episode(**attrs)
      create(:hls_video_episode, podcast: podcast, feeds: [podcast.default_feed, feed], **attrs)
    end

    describe ".status_for" do
      let(:hls_config) { create(:apple_hls_config, show_feed_binding: show_feed_binding) }

      def status(ep = episode)
        HlsAlternateAssetPublisher.status_for(ep, feed: feed.reload)
      end

      it "is nil without an enabled HLS config" do
        show_feed_binding
        assert_nil status

        hls_config.update!(enabled: false)
        assert_nil status
      end

      it "is not eligible when Apple has not enabled video for the show" do
        hls_config.update!(video_enabled_cache: false)
        create(:apple_hls_alternate_asset, episode: episode, apple_show_id: "show-1", feeder_guid: episode.item_guid)

        assert_equal :not_eligible, status
      end

      it "is pending for an eligible episode in the feed's RSS with no row" do
        hls_config
        assert_equal :pending, status(video_episode)
      end

      it "is processing while the current upload's HLS transcodes" do
        hls_config
        assert_equal :processing, status(video_episode(hls_status: "processing"))
      end

      it "is processing for a published episode whose upload is processing" do
        hls_config
        ep = video_episode(uncut_status: "processing", hls_status: nil)
        ep.stub(:feed_ready?, false) do
          assert_equal :processing, status(ep)
        end

        draft = video_episode(published_at: nil, uncut_status: "processing", hls_status: nil)
        assert_equal :not_published, status(draft)
      end

      it "is failed when the current upload's HLS transcode failed" do
        hls_config
        ep = video_episode(hls_status: "error")
        create(:apple_hls_alternate_asset, episode: ep, apple_show_id: "show-1", feeder_guid: ep.item_guid)

        assert_equal :failed, status(ep)
      end

      it "is not published or not in feed for an episode outside the feed's RSS with no row" do
        hls_config
        assert_equal :not_published, status(video_episode(published_at: nil))
        assert_equal :not_published, status(video_episode(published_at: 1.day.from_now))

        older = video_episode(published_at: 2.days.ago)
        video_episode(published_at: 1.day.ago)
        feed.update!(display_episodes_count: 1)
        assert_equal :not_in_feed, status(older)
      end

      it "is not in feed for a published episode that is not feed ready" do
        hls_config
        ep = video_episode
        ep.stub(:feed_ready?, false) do
          assert_equal :not_in_feed, status(ep)
        end
      end

      it "is not published for an unlinked row of an episode no longer in the feed's RSS" do
        hls_config
        ep = video_episode
        asset = create(:apple_hls_alternate_asset, episode: ep, apple_show_id: "show-1", feeder_guid: ep.item_guid, status: :staged)
        ep.update!(published_at: nil)

        assert_equal :not_published, status(ep)

        asset.update!(status: :linked)
        assert_equal :linked, status(ep)
      end

      it "is not eligible for an audio episode in the feed's RSS with no row" do
        hls_config
        assert_equal :not_eligible, status(create(:episode, podcast: podcast, feeds: [podcast.default_feed, feed]))
      end

      it "reads the mirror row status of an episode in the feed's RSS" do
        hls_config
        ep = video_episode
        create(:apple_hls_alternate_asset, episode: ep, apple_show_id: "show-1", feeder_guid: ep.item_guid, status: :expired)

        assert_equal :expired, status(ep)
      end
    end

    describe "heartbeats" do
      it "beats across episodes throttled to the heartbeat interval" do
        ep1 = hls_episode("https://dovetail.test/ep1.m3u8")
        ep2 = hls_episode("https://dovetail.test/ep2.m3u8")
        stub_apple_episodes([])
        stub_staged_assets([])
        stub_request(:post, "#{api_base}/stagedAlternateAssets").to_return { |req|
          attrs = JSON.parse(req.body).dig("data", "attributes")
          travel PublishingHeartbeat::HEARTBEAT_INTERVAL + 1.second
          {status: 201, body: {data: staged_json(attrs["guid"], attrs["alternateAssetContentUrl"])}.to_json}
        }

        beats = 0
        HlsAlternateAssetPublisher.publish!(
          show_feed_binding: show_feed_binding,
          episodes: [ep1, ep2],
          heartbeat: -> { beats += 1 }
        )

        assert_equal 3, beats
        assert mirror(ep1).staged?
        assert mirror(ep2).staged?
      end

      it "stops publishing remaining episodes once ownership is lost without recording an error" do
        ep1 = hls_episode("https://dovetail.test/ep1.m3u8")
        ep2 = hls_episode("https://dovetail.test/ep2.m3u8")
        stub_apple_episodes([])
        stub_staged_assets([])
        posted = []
        stub_request(:post, "#{api_base}/stagedAlternateAssets").to_return { |req|
          attrs = JSON.parse(req.body).dig("data", "attributes")
          posted << attrs["guid"]
          travel PublishingHeartbeat::HEARTBEAT_INTERVAL + 1.second
          {status: 201, body: {data: staged_json(attrs["guid"], attrs["alternateAssetContentUrl"])}.to_json}
        }

        heartbeat = -> { raise PublishingPipelineState::LostOwnershipError unless posted.empty? }
        assert_raises(PublishingPipelineState::LostOwnershipError) do
          HlsAlternateAssetPublisher.publish!(
            show_feed_binding: show_feed_binding,
            episodes: [ep1, ep2],
            heartbeat: heartbeat
          )
        end

        assert_equal [ep1.item_guid], posted
        assert_nil mirror(ep1)
        assert_nil mirror(ep2)
      end
    end
  end
end
