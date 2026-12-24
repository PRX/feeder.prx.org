require "test_helper"

describe Youtube::Recheck do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1", long_uploads_status: "eligible") }
  let(:episode) { create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago) }

  let(:videos_url) { "https://youtube.googleapis.com/youtube/v3/videos" }
  let(:channels_url) { "https://youtube.googleapis.com/youtube/v3/channels" }
  let(:json) { {"Content-Type" => "application/json"} }

  def with_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  def create_video(for_episode = episode, **attrs)
    defaults = {video_id: "vid-#{for_episode.id}", status: "published", privacy_status: "public", checked_at: 26.days.ago, api_response: {snippet: {title: "Kept"}}}
    create(:youtube_video, episode: for_episode, feed: feed, credential: credential, **defaults.merge(attrs))
  end

  # What feeder has of the video, read afresh
  def facade(video)
    video.reload.youtube_episode
  end

  def title(video)
    facade(video).remote.dig("snippet", "title")
  end

  def resource(video, upload_status: "processed", privacy: "public")
    {id: video.video_id, snippet: {title: "On YouTube"}, status: {uploadStatus: upload_status, privacyStatus: privacy}}
  end

  def stub_channels(status: 200, long_uploads: "allowed")
    body = {items: [{id: "UC1", snippet: {title: "Renamed"}, status: {longUploadsStatus: long_uploads}}]}
    stub_request(:get, channels_url).with(query: hash_including(mine: "true")).to_return(status: status, body: body.to_json, headers: json)
  end

  def stub_list(*items, status: 200, reason: nil)
    body = reason ? {error: {message: "Refused", errors: [{reason: reason}]}} : {items: items}
    stub_request(:get, videos_url).with(query: hash_including(part: "snippet,status,processingDetails"))
      .to_return(status: status, body: body.to_json, headers: json)
  end

  it "refreshes what it keeps about videos it has not looked at lately" do
    stale = create_video
    fresh = create_video(create(:hls_video_episode, podcast: podcast), checked_at: 1.day.ago)
    stub_channels
    list = stub_request(:get, videos_url).with(query: hash_including(id: stale.video_id))
      .to_return(status: 200, body: {items: [resource(stale, privacy: "unlisted")]}.to_json, headers: json)

    Youtube::Recheck.run!

    assert_requested list, times: 1
    assert_in_delta Time.current, facade(stale).sync_log.updated_at, 5.seconds
    assert_equal "On YouTube", title(stale)
    assert_equal "unlisted", facade(stale).privacy_status
    assert facade(stale).published?
    assert_in_delta 1.day.ago, facade(fresh).sync_log.updated_at, 5.seconds
    assert_equal "Kept", title(fresh)
  end

  it "finds videos that were deleted or rejected on youtube" do
    deleted = create_video
    rejected = create_video(create(:hls_video_episode, podcast: podcast))
    stub_channels
    stub_list(resource(rejected, upload_status: "rejected").deep_merge(status: {rejectionReason: "copyright"}))

    Youtube::Recheck.run!

    assert facade(deleted).missing?
    assert facade(rejected).rejected?
    assert_equal "copyright", facade(rejected).rejection_reason
  end

  it "finds a missing video again" do
    video = create_video(status: "missing", api_response: nil)
    stub_channels
    stub_list(resource(video))

    Youtube::Recheck.run!

    assert facade(video).ready?
  end

  it "leaves uploads that are still on their way" do
    create_video(video_id: nil, status: "uploading")
    stub_channels

    Youtube::Recheck.run!

    assert_not_requested :get, videos_url, query: hash_including({})
  end

  it "leaves a video that was replaced" do
    create_video(superseded_at: 1.day.ago)
    create_video(video_id: nil, status: "pending")
    Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: episode.id, external_show_id: "UC1", external_id: "vid-#{episode.id}")
      .update_column(:updated_at, 26.days.ago)
    stub_channels

    Youtube::Recheck.run!

    assert_not_requested :get, videos_url, query: hash_including({})
  end

  it "reads the channel again" do
    credential
    channels = stub_channels

    Youtube::Recheck.run!

    assert_requested channels
    assert_equal "Renamed", credential.reload.channel_title
    assert credential.long_uploads?
  end

  it "finds a connection that stopped working, and carries on with the rest" do
    credential.update!(access_token_expires_at: 1.minute.ago)
    create_video
    stub_request(:post, Youtube::Oauth::TOKEN_URL).to_return(status: 400, body: {error: "invalid_grant"}.to_json)

    other_podcast = create(:podcast)
    other = create(:youtube_credential, account_id: other_podcast.account_id, channel_id: "UC2", access_token: "other-token")
    channels = stub_request(:get, channels_url).with(query: hash_including(mine: "true"), headers: {"Authorization" => "Bearer other-token"})
      .to_return(status: 200, body: {items: [{id: "UC2", snippet: {title: "Other"}, status: {longUploadsStatus: "allowed"}}]}.to_json, headers: json)

    Youtube::Recheck.run!

    assert credential.reload.revoked?
    assert_requested channels
    assert_equal "Other", other.reload.channel_title
  end

  it "does not raise when youtube cannot be asked" do
    video = create_video
    stub_channels
    stub_list(status: 500, reason: "backendError")

    Youtube::Recheck.run!

    assert facade(video).published?
    assert_equal "Kept", title(video)
  end

  it "stops for the day when the quota is used up" do
    video = create_video
    channels = stub_channels
    stub_list(status: 403, reason: "quotaExceeded")

    with_cache do
      Youtube::Recheck.run!

      assert Youtube::Quota.exhausted?(:queries)
      assert facade(video).published?

      Youtube::Recheck.run!
      assert_requested channels, times: 1
    end
  end

  it "deletes what it could not refresh in 30 days" do
    credential.mark_revoked!
    expired = create_video(checked_at: 31.days.ago)
    recent = create_video(create(:hls_video_episode, podcast: podcast), checked_at: 29.days.ago)
    orphan = create_video(create(:hls_video_episode, podcast: podcast), credential: nil, channel_id: "UC1", checked_at: 40.days.ago)

    Youtube::Recheck.run!

    assert_nil facade(expired).sync_log.api_response
    assert_equal "vid-#{episode.id}", facade(expired).sync_log.external_id
    assert facade(expired).published?
    assert_equal "Kept", title(recent)
    assert_nil facade(orphan).sync_log.api_response
  end

  it "does nothing when youtube is not set up" do
    create_video

    Youtube.stub(:configured?, false) do
      Youtube::Recheck.run!
    end

    assert_not_requested :any, /googleapis/
  end
end
