require "test_helper"

describe PublishFeedJob do
  let(:stub_client) { Aws::S3::Client.new(stub_responses: true) }
  let(:episode) { create(:episode, prx_uri: "/api/v1/stories/87683") }
  let(:podcast) { episode.podcast }
  let(:feed) { create(:feed, podcast: podcast, slug: "adfree") }
  let(:private_feed) { create(:apple_feed, podcast: podcast) }

  let(:job) { PublishFeedJob.new }

  it "knows the right bucket to write to" do
    assert_equal job.s3_bucket, "test-prx-feed"
    ENV["FEEDER_STORAGE_BUCKET"] = "foo"
    assert_equal job.s3_bucket, "foo"
    ENV["FEEDER_STORAGE_BUCKET"] = "test-prx-feed"
  end

  describe "saving the rss file" do
    before do
      stub_request(:head, episode.enclosure_url).to_return(status: 200)
      stub_request(:get, /#{ENV["PODPING_HOST"]}/).to_return(status: 200)
      stub_request(:post, /pubsubhubbub/).to_return(status: 204)
    end

    describe "#perform" do
      it "transitions to the error state upon general error" do
        job.stub(:s3_client, stub_client) do
          pqi = PublishingPipelineState.start_pipeline!(podcast)
          # Simulate some method blowing up
          PublishingPipelineState.stub(:publish_rss!, ->(*, **) { raise "some general" }) do
            assert_raises(RuntimeError) { job.perform(podcast, pqi) }
            assert_equal ["created", "started", "error_rss", "error"], PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
          end
        end
      end
    end

    it "can save a podcast file" do
      job.stub(:s3_client, stub_client) do
        refute_nil job.save_file(podcast, podcast.default_feed)
        refute_nil job.save_file(podcast, feed)
      end
    end

    describe "#update_first_publish_episodes" do
      it "only records a timestamp if it's published to the default feed" do
        assert_nil podcast.episodes.first.first_rss_published_at

        job.stub(:s3_client, stub_client) do
          job.save_file(podcast, feed)
          assert_nil podcast.episodes.first.first_rss_published_at
        end
      end

      it "records the timestamp when the episode is published to rss" do
        assert_nil podcast.episodes.first.first_rss_published_at

        job.stub(:s3_client, stub_client) do
          rss_builder = FeedBuilder.new(podcast, podcast.default_feed)
          job.after_publish_rss(podcast, podcast.default_feed, rss_builder.episodes)
          refute_nil podcast.episodes.first.first_rss_published_at
          assert_in_delta podcast.episodes.first.first_rss_published_at, DateTime.now, 15.seconds
        end
      end

      it "makes head requests for first published episodes if 10 or less" do
        episode_1 = create(:episode_with_media, podcast: podcast)
        episode_2 = create(:episode_with_media, podcast: podcast)
        episode_3 = create(:episode_with_media, podcast: podcast)

        stub_head_1 = stub_request(:head, episode_1.enclosure_url)
        stub_head_2 = stub_request(:head, episode_2.enclosure_url)
        stub_head_3 = stub_request(:head, episode_3.enclosure_url)

        job.stub(:s3_client, stub_client) do
          rss_builder = FeedBuilder.new(podcast, podcast.default_feed)
          job.after_publish_rss(podcast, podcast.default_feed, rss_builder.episodes)

          assert_requested(stub_head_1)
          assert_requested(stub_head_2)
          assert_requested(stub_head_3)
        end
      end

      it "does not make head requests if there are more than 10 episodes being published for the first time" do
        mock_eps = Minitest::Mock.new
        mock_eps.expect :count, 11
        mock_eps.expect :update_all, true do |opts|
          assert opts[:first_rss_published_at].is_a?(DateTime)
        end
        mock_eps.expect :first, {enclosure_url: "mock_url"}

        job.stub(:episodes, mock_eps) do
          stub = stub_request(:head, mock_eps.first[:enclosure_url])
          job.update_first_publish_episodes(mock_eps)

          assert_not_requested(stub)
          mock_eps.verify
        end
      end
    end

    describe "validations of the publishing pipeline" do
      it "can process publishing a podcast" do
        job.stub(:s3_client, stub_client) do
          PublishFeedJob.stub(:perform_later, nil) do
            PublishingPipelineState.start_pipeline!(podcast)
          end

          pub_item = PublishingQueueItem.unfinished_items(podcast).first

          rss = job.perform(podcast, pub_item)
          refute_nil rss
          refute_nil job.put_object
          assert_nil job.copy_object

          # it sets the job id on the publishing queue item
          pub_item.reload
          refute_nil pub_item.job_id
          assert_equal pub_item.job_id, job.job_id
        end
      end

      [
        [:publish_rss!, nil],
        [:retry!, Apple::RetryPublishingError.new("retry")],
        [:error!, RuntimeError.new("boom")]
      ].each do |transition, failure|
        it "stops without writing state when its pipeline is replaced before #{transition}" do
          old_pqi = PublishingPipelineState.start_pipeline!(podcast)
          new_pqi = nil
          original = PublishingPipelineState.method(transition)

          reap_then_transition = ->(*args) {
            travel PublishingPipelineState::HEARTBEAT_STALE_AFTER + 1.second
            PublishingPipelineState.expire_if_stale!(podcast)
            new_pqi = PublishingPipelineState.start_pipeline!(podcast)
            original.call(*args)
          }

          feeds = failure ? -> { raise failure } : [podcast.default_feed]
          podcast.stub(:feeds, feeds) do
            PublishingPipelineState.stub(transition, reap_then_transition) do
              job.stub(:save_file, FeedBuilder.new(podcast, podcast.default_feed)) do
                job.perform(podcast, old_pqi)
              end
            end
          end

          assert_equal ["created", "started", "expired"], old_pqi.publishing_pipeline_states.order(:id).pluck(:status)
          assert_equal ["created"], new_pqi.publishing_pipeline_states.pluck(:status)
        end
      end

      it "will skip the publishing if the pub items are mismatched" do
        job.stub(:s3_client, stub_client) do
          PublishFeedJob.stub(:perform_later, nil) do
            PublishingPipelineState.start_pipeline!(podcast)
          end

          current_item = PublishingQueueItem.current_unfinished_item(podcast)
          pub_item = PublishingQueueItem.create(podcast: podcast)
          assert job.mismatched_publishing_item?(podcast, pub_item)
          assert_equal :mismatched, job.perform(podcast, pub_item)
          assert_nil current_item.reload.job_id
        end
      end

      it "aborts cleanly without erroring the pipeline on duplicate delivery of an already-started pub item" do
        pqi = PublishingPipelineState.start_pipeline!(podcast)
        PublishingPipelineState.start!(pqi, job_id: job.job_id)

        rss_called = false
        job.stub(:publish_rss, ->(*) { rss_called = true }) do
          job.perform(podcast, pqi)
        end

        refute rss_called
        assert_equal ["created", "started"], pqi.publishing_pipeline_states.order(:id).pluck(:status)
        assert_equal job.job_id, pqi.reload.job_id
      end

      it "will skip the publishing if the pub items are null" do
        job.stub(:s3_client, stub_client) do
          assert PublishingQueueItem.unfinished_items(podcast).empty?

          assert job.null_publishing_item?(podcast, nil)
          assert_equal :null, job.perform(podcast, nil)

          # There is no currently running publishing pipeline
          pub_item = PublishingQueueItem.create(podcast: podcast)
          assert job.null_publishing_item?(podcast, pub_item)

          private_feed.stub(:publish_integration!, true) do
            assert_equal :null, job.perform(podcast, pub_item)
          end

          # `settle_remaining` is called at the end of the publishing job
          # This means pub_item has been picked up and scheduled
          assert_equal "created", pub_item.reload.last_pipeline_state
          PublishingPipelineState.complete!(pub_item)
          assert_equal "complete", pub_item.reload.last_pipeline_state

          # Start a pipeline: Create publishing item and transition that item's pipeline to :created
          queue_item = PublishingPipelineState.start_pipeline!(podcast)

          refute job.null_publishing_item?(podcast, queue_item)
          private_feed.stub(:publish_integration!, true) do
            refute_equal :null, job.perform(podcast, queue_item)
          end
        end
      end
    end
  end

  describe "publishing Apple and Megaphone from one feed" do
    let(:podcast) { create(:podcast) }
    let(:mixed_feed) { create(:megaphone_feed, podcast: podcast) }
    let(:apple_config) { create(:delegated_delivery_config, feed: mixed_feed) }
    let(:calls) { [] }

    def publish_mixed_feed(apple_error: nil, megaphone_error: nil)
      apple_config
      mixed_feed.reload
      podcast.stub(:feeds, [mixed_feed]) do
        errors = {apple: apple_error, megaphone: megaphone_error}
        mixed_feed.stub(:publish_integration!, ->(integration, heartbeat:) {
          calls << integration
          raise errors[integration] if errors[integration]
        }) do
          job.stub(:publish_rss, ->(*) { calls << :rss }) do
            queue_item = PublishingPipelineState.start_pipeline!(podcast)
            job.perform(podcast, queue_item)
          end
        end
      end
    end

    it "publishes both integrations before RSS with distinct log contexts" do
      logs = capture_json_logs { publish_mixed_feed }

      assert_equal [:apple, :megaphone, :rss], calls
      starts = logs.select { |line| line["msg"] == "Starting integration feed publish" }
      assert_equal ["apple", "megaphone"], starts.map { |line| line["integration"] }
      assert_equal [mixed_feed.id, mixed_feed.id], starts.map { |line| line["feed_id"] }
    end

    it "uses Apple's nonblocking policy even when Megaphone blocks RSS" do
      apple_config.update!(sync_blocks_rss: false)
      assert mixed_feed.megaphone_config.sync_blocks_rss

      publish_mixed_feed(apple_error: Apple::AssetStateTimeoutError.new([]))

      assert_equal [:apple, :megaphone, :rss], calls
      assert PublishingPipelineState.complete?(podcast)
    end

    it "uses Apple's blocking policy even when Megaphone allows RSS" do
      apple_config.update!(sync_blocks_rss: true)
      mixed_feed.megaphone_config.update!(sync_blocks_rss: false)

      publish_mixed_feed(apple_error: Apple::AssetStateTimeoutError.new([]))

      assert_equal [:apple], calls
      assert_equal "retry", PublishingPipelineState.most_recent_state(podcast).status
    end

    it "uses Megaphone's blocking policy even when Apple allows RSS" do
      apple_config.update!(sync_blocks_rss: false)
      mixed_feed.megaphone_config.update!(sync_blocks_rss: true)

      assert_raises(RuntimeError) { publish_mixed_feed(megaphone_error: RuntimeError.new("Megaphone failed")) }

      assert_equal [:apple, :megaphone], calls
    end

    it "publishes Megaphone when Apple is paused" do
      apple_config.update!(publish_enabled: false)

      publish_mixed_feed

      assert_equal [:megaphone, :rss], calls
    end

    it "publishes Apple when Megaphone is paused" do
      apple_config
      mixed_feed.megaphone_config.update!(publish_enabled: false)

      publish_mixed_feed

      assert_equal [:apple, :rss], calls
    end
  end

  describe "publishing to two Apple feeds" do
    let(:podcast) { create(:podcast) }
    let(:key) { create(:apple_key, account_id: podcast.account_id) }
    let(:delivery_feeds) do
      podcast.update!(apple_key: key)
      2.times.map do
        public_feed = create(:public_feed, podcast: podcast)
        binding = create(:apple_show_feed_binding, feed: public_feed)
        delivery_feed = create(:private_feed, podcast: podcast)
        create(:delegated_delivery_config, feed: delivery_feed, key: key, show_feed_binding: binding)
        delivery_feed.reload
      end
    end
    let(:calls) { [] }

    def publish_both_feeds(errors = {})
      actions = delivery_feeds.map do |feed|
        ->(integration, heartbeat:) {
          assert_equal :apple, integration
          calls << [:integration, feed.id]
          Rails.logger.info("Publishing test episode")
          raise errors[feed.id] if errors[feed.id]
        }
      end
      capture_json_logs do
        podcast.stub(:feeds, delivery_feeds) do
          delivery_feeds[0].stub(:publish_integration!, actions[0]) do
            delivery_feeds[1].stub(:publish_integration!, actions[1]) do
              job.stub(:publish_rss, ->(_, _, feed) { calls << [:rss, feed.id] }) do
                queue_item = PublishingPipelineState.start_pipeline!(podcast)
                job.perform(podcast, queue_item)
              end
            end
          end
        end
      end
    end

    it "publishes both feeds before RSS and identifies each publisher's logs" do
      logs = publish_both_feeds

      assert_equal delivery_feeds.map { |feed| [:integration, feed.id] } +
        delivery_feeds.map { |feed| [:rss, feed.id] }, calls
      assert PublishingPipelineState.complete?(podcast)
      starts = logs.select { |line| line["msg"] == "Starting integration feed publish" }
      finishes = logs.select { |line| line["msg"] == "Completed integration feed publish" }
      nested = logs.select { |line| line["msg"] == "Publishing test episode" }
      assert_equal delivery_feeds.map(&:id), starts.map { |line| line["feed_id"] }
      assert_equal delivery_feeds.map(&:id), finishes.map { |line| line["feed_id"] }
      delivery_feeds.each_with_index do |feed, index|
        assert_equal "apple", starts[index]["integration"]
        assert_includes nested[index]["tags"], "integration:apple"
        assert_includes nested[index]["tags"], "feed:#{feed.id}"
        refute_includes nested[index]["tags"], "feed:#{delivery_feeds[1 - index].id}"
      end
      completion = logs.find { |line| line["to_state"] == "complete" }
      refute completion["tags"].any? { |tag| tag.start_with?("feed:", "integration:") }
    end

    it "stops before the second feed and RSS on a blocking timeout" do
      first = delivery_feeds.first
      logs = publish_both_feeds(first.id => Apple::AssetStateTimeoutError.new([]))

      assert_equal [[:integration, first.id]], calls
      assert_equal "retry", PublishingPipelineState.most_recent_state(podcast).status
      timeout = logs.find { |line| line["msg"] == "Apple asset processing timeout" }
      assert_includes timeout["tags"], "feed:#{first.id}"
      refute logs.any? { |line| line["msg"] == "Completed integration feed publish" }
    end

    it "continues to the second feed and RSS after a nonblocking failure" do
      first = delivery_feeds.first
      first.delegated_delivery_config.update!(sync_blocks_rss: false)
      logs = publish_both_feeds(first.id => StandardError.new("Delivery failed"))

      assert_equal delivery_feeds.map { |feed| [:integration, feed.id] } +
        delivery_feeds.map { |feed| [:rss, feed.id] }, calls
      assert PublishingPipelineState.complete?(podcast)
      failure = logs.find { |line| line["msg"] == "Integration feed publish failed" }
      assert_equal first.id, failure["feed_id"]
      assert_equal "apple", failure["integration"]
      assert_includes failure["tags"], "feed:#{first.id}"
      finishes = logs.select { |line| line["msg"] == "Completed integration feed publish" }
      assert_equal [delivery_feeds.last.id], finishes.map { |line| line["feed_id"] }
    end

    it "skips RSS when the second feed requires a retry" do
      second = delivery_feeds.last
      publish_both_feeds(second.id => Apple::AssetStateTimeoutError.new([]))

      assert_equal delivery_feeds.map { |feed| [:integration, feed.id] }, calls
      assert_equal "retry", PublishingPipelineState.most_recent_state(podcast).status
    end
  end

  describe "publishing YouTube" do
    include ActiveJob::TestHelper

    let(:podcast) { create(:podcast) }
    let(:youtube_feed) do
      feed = podcast.default_feed
      create(:youtube_channel_feed_binding, feed: feed)
      create(:youtube_config, feed: feed)
      feed.reload
    end
    let(:calls) { [] }
    let(:videos_url) { "https://youtube.googleapis.com/youtube/v3/videos" }
    let(:json) { {"Content-Type" => "application/json"} }

    def create_video(**attrs)
      episode = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)
      defaults = {video_id: "vid1", metadata_digest: Youtube::Metadata.new(episode, youtube_feed).digest}
      create(:youtube_video, episode: episode, feed: youtube_feed, credential: youtube_feed.youtube_channel_feed_binding.credential, **defaults.merge(attrs))
    end

    # Run the pipeline for the feed, without building its RSS
    def run_pipeline(queue_item = PublishingPipelineState.start_pipeline!(podcast))
      capture_json_logs do
        podcast.stub(:feeds, [youtube_feed]) do
          job.stub(:publish_rss, ->(*) { calls << :rss }) do
            job.perform(podcast, queue_item)
          end
        end
      end
    end

    # What Podcast.release! does every five minutes
    def retry_pipeline
      PublishingPipelineState.retry_failed_pipelines!
      run_pipeline(PublishingQueueItem.current_unfinished_item(podcast))
    end

    def run_publish_job
      perform_enqueued_jobs(only: Youtube::PublishJob)
    end

    def pipeline_statuses
      PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
    end

    def status(video)
      video.reload.youtube_episode.status
    end

    it "is one of the feed's integrations" do
      assert_equal [:youtube], youtube_feed.integration_types
    end

    it "has nothing to do for a feed whose videos are all in order" do
      create_video(status: "published", privacy_status: "public")

      run_pipeline

      assert_equal [:rss], calls
      assert_includes pipeline_statuses, "published_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert_empty PublishingPipelineState.latest_failed_podcasts
      assert_no_enqueued_jobs only: Youtube::PublishJob
    end

    it "starts a job for videos with work left, and has the pipeline come back" do
      create_video(status: "processing", uploaded_at: 1.minute.ago)

      logs = run_pipeline

      # youtube is only asked by the job, so RSS never waits on it
      assert_equal [:rss], calls
      assert_not_requested :any, /googleapis/
      assert_enqueued_with(job: Youtube::PublishJob, args: [youtube_feed])
      assert_includes pipeline_statuses, "error_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert_equal [podcast], PublishingPipelineState.latest_failed_podcasts.to_a
      unfinished = logs.find { |line| line["msg"] == "YouTube videos unfinished" }
      assert_equal 30, unfinished["level"]
      assert_includes unfinished["tags"], "integration:youtube"
      refute logs.any? { |line| line["msg"] == "Integration feed publish failed" }
    end

    it "starts a job for an episode that is due a video" do
      youtube_feed.youtube_config.update_column(:publish_after, 1.week.ago)
      episode = create(:hls_video_episode, podcast: podcast, published_at: 1.day.ago)

      run_pipeline

      assert_enqueued_with(job: Youtube::PublishJob, args: [youtube_feed])
      assert_nil episode.youtube_video(youtube_feed.youtube_channel_feed_binding.channel_id)
      assert_equal [podcast], PublishingPipelineState.latest_failed_podcasts.to_a

      run_publish_job

      assert episode.youtube_video(youtube_feed.youtube_channel_feed_binding.channel_id)
      assert_enqueued_with(job: Youtube::UploadVideoJob)
    end

    it "does not come back for a video that youtube rejected" do
      create_video(status: "rejected", rejection_reason: "duplicate")

      run_pipeline

      assert_no_enqueued_jobs only: Youtube::PublishJob
      assert_empty PublishingPipelineState.latest_failed_podcasts
    end

    it "records an unexpected YouTube failure and still publishes RSS" do
      logs = Youtube::Publisher.stub_any_instance(:mark_deliveries!, -> { raise StandardError.new("unexpected") }) do
        run_pipeline
      end

      assert_equal [:rss], calls
      assert_includes pipeline_statuses, "error_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert logs.any? { |line| line["msg"] == "Integration feed publish failed" }
    end

    it "is retried by the pipeline until the video is live" do
      video = create_video(status: "processing", privacy_status: "private", uploaded_at: 1.minute.ago)
      listed = ->(upload_status) {
        {status: 200, headers: json, body: {items: [{id: "vid1", snippet: {categoryId: "22"}, status: {uploadStatus: upload_status, privacyStatus: "private"}}]}.to_json}
      }
      stub_request(:get, videos_url).with(query: hash_including({})).to_return(listed.call("uploaded"), listed.call("processed"))
      stub_request(:put, videos_url).with(query: hash_including({})).to_return(status: 200, headers: json, body: {id: "vid1", status: {}}.to_json)

      run_pipeline
      run_publish_job

      assert_equal :processing, status(video)
      assert_equal [podcast], PublishingPipelineState.latest_failed_podcasts.to_a

      retry_pipeline
      run_publish_job

      assert_equal :published, status(video)
      assert video.youtube_episode.delivery_status.delivered?
      # the pipeline finds out on its next run
      assert_equal [podcast], PublishingPipelineState.latest_failed_podcasts.to_a

      retry_pipeline

      assert_equal [:rss, :rss, :rss], calls
      assert PublishingPipelineState.complete?(podcast)
      assert_empty PublishingPipelineState.latest_failed_podcasts
      assert_no_enqueued_jobs only: Youtube::PublishJob
    end

    it "keeps coming back for a video that cannot be updated yet" do
      video = create_video(status: "ready", privacy_status: "private")
      stub_request(:get, videos_url).with(query: hash_including({}))
        .to_return(status: 403, body: {error: {message: "Quota used up", errors: [{reason: "quotaExceeded"}]}}.to_json, headers: json)

      run_pipeline
      run_publish_job

      assert_equal :ready, status(video)
      assert_match(/quotaExceeded/, video.last_error)

      retry_pipeline

      assert_equal [:rss, :rss], calls
      assert_enqueued_with(job: Youtube::PublishJob, args: [youtube_feed])
      assert_equal [podcast], PublishingPipelineState.latest_failed_podcasts.to_a
    end

    it "skips feeds that are not publishing to YouTube" do
      youtube_feed.youtube_config.update!(publish_enabled: false)
      create_video(status: "processing")

      run_pipeline

      assert_equal [:rss], calls
      assert_no_enqueued_jobs only: Youtube::PublishJob
      assert_empty PublishingPipelineState.latest_failed_podcasts
    end

    it "skips feeds whose channel needs reconnecting" do
      youtube_feed.youtube_channel_feed_binding.credential.mark_revoked!
      create_video(status: "processing")

      run_pipeline

      assert_equal [:rss], calls
      assert_no_enqueued_jobs only: Youtube::PublishJob
    end
  end

  describe "publishing Apple HLS" do
    let(:podcast) { create(:podcast) }
    let(:hls_feed) do
      podcast.update!(apple_key: create(:apple_key, account_id: podcast.account_id))
      feed = create(:public_feed, podcast: podcast)
      show_feed_binding = create(:apple_show_feed_binding, feed: feed)
      create(:apple_hls_config, show_feed_binding: show_feed_binding)
      feed.reload
    end
    let(:calls) { [] }

    def stub_show(video_enabled, status: 200)
      show_id = hls_feed.apple_show_feed_binding.apple_show_id
      body = {data: {id: show_id, type: "shows", attributes: {alternateAssetVideoEnabled: video_enabled}}}.to_json
      stub_request(:get, "https://aardvark.prx.org/shows/#{show_id}").to_return(status: status, body: body)
    end

    def hls_config
      hls_feed.apple_show_feed_binding.hls_config.reload
    end

    def publish_hls_feed(hls_error: nil, hls_assets: [], video_enabled: true)
      stub_show(video_enabled) unless video_enabled.nil?

      publisher = ->(show_feed_binding:, episodes:, heartbeat:) {
        assert_equal hls_feed.apple_show_feed_binding, show_feed_binding
        calls << :hls
        heartbeat.call
        raise hls_error if hls_error
        hls_assets
      }
      capture_json_logs do
        podcast.stub(:feeds, [hls_feed]) do
          Apple::HlsAlternateAssetPublisher.stub(:publish!, publisher) do
            job.stub(:publish_rss, ->(*) { calls << :rss }) do
              queue_item = PublishingPipelineState.start_pipeline!(podcast)
              job.perform(podcast, queue_item)
            end
          end
        end
      end
    end

    it "stages HLS before RSS" do
      logs = publish_hls_feed

      assert_equal [:hls, :rss], calls
      assert PublishingPipelineState.complete?(podcast)
      start = logs.find { |line| line["msg"] == "Starting Apple HLS publish" }
      assert_includes start["tags"], "feed:#{hls_feed.id}"
    end

    it "records an HLS failure and still publishes RSS" do
      logs = publish_hls_feed(hls_error: StandardError.new("Apple down"))

      assert_equal [:hls, :rss], calls
      statuses = PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
      assert_includes statuses, "error_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert logs.any? { |line| line["msg"] == "Apple HLS publish failed" }
    end

    it "logs an HLS episode failure without failing the pipeline" do
      logs = publish_hls_feed(hls_assets: [Apple::HlsAlternateAsset.new(status: :staged), Apple::HlsAlternateAsset.new(status: :error)])

      assert_equal [:hls, :rss], calls
      statuses = PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
      refute_includes statuses, "error_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert_empty PublishingPipelineState.latest_failed_podcasts
      failure = logs.find { |line| line["msg"] == "Apple HLS publish had episode failures" }
      assert_equal 1, failure["failed"]
      refute logs.any? { |line| line["msg"] == "Completed Apple HLS publish" }
    end

    it "skips HLS without reading the show when the config is disabled" do
      hls_feed.apple_show_feed_binding.hls_config.update!(enabled: false)

      publish_hls_feed(video_enabled: nil)

      assert_equal [:rss], calls
    end

    it "publishes HLS once Apple enables video for the show" do
      hls_feed.apple_show_feed_binding.hls_config.update!(video_enabled_cache: false, last_checked_at: 1.day.ago)

      publish_hls_feed(video_enabled: true)

      assert_equal [:hls, :rss], calls
      assert hls_config.publishable?
      assert_in_delta Time.current, hls_config.last_checked_at, 1.minute
    end

    it "skips HLS once Apple revokes video for the show" do
      logs = publish_hls_feed(video_enabled: false)

      assert_equal [:rss], calls
      assert hls_config.not_eligible?
      assert PublishingPipelineState.complete?(podcast)
      assert logs.any? { |line| line["msg"] == "Skipping Apple HLS publish, Apple has not enabled video for the show" }
    end

    it "records a failed show read and still publishes RSS" do
      stub_show(true, status: 403)

      logs = publish_hls_feed(video_enabled: nil)

      assert_equal [:rss], calls
      assert hls_config.publishable?
      statuses = PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
      assert_includes statuses, "error_integration"
      assert PublishingPipelineState.complete?(podcast)
      assert logs.any? { |line| line["msg"] == "Apple HLS publish failed" }
    end

    it "aborts HLS publish without publishing RSS once ownership is lost" do
      stub_show(true)
      old_pqi = PublishingPipelineState.start_pipeline!(podcast)
      new_pqi = nil

      publisher = ->(show_feed_binding:, episodes:, heartbeat:) {
        travel PublishingPipelineState::HEARTBEAT_STALE_AFTER + 1.second
        PublishingPipelineState.expire_if_stale!(podcast)
        new_pqi = PublishingPipelineState.start_pipeline!(podcast)
        heartbeat.call
        flunk "continued HLS publish after losing ownership"
      }

      podcast.stub(:feeds, [hls_feed]) do
        Apple::HlsAlternateAssetPublisher.stub(:publish!, publisher) do
          job.stub(:publish_rss, ->(*) { flunk "Published rss after losing ownership" }) do
            job.perform(podcast, old_pqi)
          end
        end
      end

      assert_equal ["created", "started", "expired"], old_pqi.publishing_pipeline_states.order(:id).pluck(:status)
      assert_equal ["created"], new_pqi.publishing_pipeline_states.pluck(:status)
    end
  end

  describe "publishing to apple" do
    let(:podcast) { create(:podcast) }
    let(:public_feed) { podcast.default_feed }
    let(:private_feed) { create(:apple_feed, podcast: podcast) }
    let(:apple_feed) { private_feed }
    let(:delegated_delivery_config) { private_feed.delegated_delivery_config }
    let(:apple_publisher) { delegated_delivery_config.build_publisher }

    before do
      assert private_feed.persisted?
      assert delegated_delivery_config.persisted?
    end

    describe "#perform" do
      it "transitions to the error state upon general apple error" do
        job.stub(:s3_client, stub_client) do
          pqi = PublishingPipelineState.start_pipeline!(podcast)
          # Simulate some method blowing up
          private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise "random apple error" }) do
            podcast.stub(:feeds, [private_feed]) do
              assert_raises(RuntimeError) { job.perform(podcast, pqi) }
              assert_equal ["created", "started", "error_integration", "error"], PublishingPipelineState.where(podcast: podcast).latest_pipelines.order(id: :asc).pluck(:status)
            end
          end
        end
      end

      it "passes the integration a heartbeat for its checkpoints" do
        pqi = PublishingPipelineState.start_pipeline!(podcast)
        calls = []

        beat = ->(item) { calls << [:beat, item] }
        integration = ->(_integration, heartbeat:) {
          calls << [:integration]
          heartbeat.call
        }
        rss = ->(*) {
          calls << [:rss]
          FeedBuilder.new(podcast, private_feed)
        }

        PublishingPipelineState.stub(:heartbeat!, beat) do
          private_feed.stub(:publish_integration!, integration) do
            podcast.stub(:feeds, [private_feed]) do
              job.stub(:save_file, rss) do
                job.perform(podcast, pqi)
              end
            end
          end
        end

        assert_equal [[:integration], [:beat, pqi], [:rss]], calls
        assert_equal "complete", pqi.reload.last_pipeline_state
        refute_nil pqi.heartbeat_at
      end

      it "aborts when a wait-loop heartbeat finds its pipeline expired" do
        old_pqi = PublishingPipelineState.start_pipeline!(podcast)
        new_pqi = nil
        ticks = 0

        waiting = ->(_integration, heartbeat:) {
          Apple::ApiWaiting.wait_for([:ep], wait_interval: 0.seconds) do |remaining|
            ticks += 1
            heartbeat.call
            travel PublishingPipelineState::HEARTBEAT_STALE_AFTER + 1.second
            PublishingPipelineState.expire_if_stale!(podcast)
            new_pqi = PublishingPipelineState.start_pipeline!(podcast)
            remaining
          end
        }

        private_feed.stub(:publish_integration!, waiting) do
          podcast.stub(:feeds, [private_feed]) do
            job.stub(:save_file, ->(*) { flunk "Published rss after losing ownership" }) do
              job.perform(podcast, old_pqi)
            end
          end
        end

        assert_equal 2, ticks
        assert_equal ["created", "started", "expired"], old_pqi.publishing_pipeline_states.order(:id).pluck(:status)
        assert_equal ["created"], new_pqi.publishing_pipeline_states.pluck(:status)
        assert_nil new_pqi.reload.heartbeat_at
      end
    end

    describe "when the delegated delivery config is present" do
      it "does not schedule publishing to apple if the config is marked as not publishable" do
        apple_feed.delegated_delivery_config.update!(publish_enabled: false)

        private_feed.stub(:publish_integration!, ->(*) { flunk "Published a disabled integration" }) do
          assert_nil job.publish_integration(podcast, nil, apple_feed, :apple)
        end
      end

      it "does run the apple publishing if the config is present and marked as publishable" do
        assert apple_feed.delegated_delivery_config.present?
        assert apple_feed.delegated_delivery_config.publish_enabled
        pqi = PublishingPipelineState.start_pipeline!(podcast)
        private_feed.stub(:publish_integration!, :publishing_apple!) do
          assert_equal :publishing_apple!, job.publish_integration(podcast, pqi, apple_feed, :apple)
        end
      end

      it "re-raises lost ownership instead of recording an integration error" do
        old_pqi = PublishingPipelineState.start_pipeline!(podcast)
        travel PublishingPipelineState::HEARTBEAT_STALE_AFTER + 1.second
        PublishingPipelineState.expire_if_stale!(podcast)
        new_pqi = PublishingPipelineState.start_pipeline!(podcast)

        private_feed.stub(:publish_integration!, :publishing_apple!) do
          assert_raises(PublishingPipelineState::LostOwnershipError) do
            job.publish_integration(podcast, old_pqi, apple_feed, :apple)
          end
        end

        assert_equal ["created"], new_pqi.publishing_pipeline_states.pluck(:status)
        assert_equal ["created", "expired"], old_pqi.publishing_pipeline_states.order(:id).pluck(:status)
      end

      describe "when the apple publishing fails" do
        before do
          # Simulate a publishing attempt
          PublishingQueueItem.create!(podcast: feed.podcast)
        end

        let(:episode1) { build(:uploaded_apple_episode, show: apple_publisher.show) }
        let(:episode2) { build(:uploaded_apple_episode, show: apple_publisher.show) }
        let(:episodes) { [episode1, episode2] }

        it "logs AssetStateTimeoutError with escalating levels based on duration" do
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled

          # [duration_seconds, expected_log_level_int]
          # Bunyan log levels: 30=info, 40=warn, 50=error
          expected_level_for_durations = [
            [1000, 30],  # info (< 20 min)
            [1200, 40],  # warn (>= 20 min)
            [2099, 40],  # warn (< 35 min)
            [2100, 50]   # error (>= 35 min)
          ]

          expected_level_for_durations.each do |(duration, level)|
            PublishFeedJob.stub(:s3_client, stub_client) do
              episode1.stub(:measure_asset_processing_duration, duration) do
                episode2.stub(:measure_asset_processing_duration, nil) do
                  private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise Apple::AssetStateTimeoutError.new(episodes) }) do
                    podcast.stub(:feeds, [private_feed]) do
                      lines = capture_json_logs do
                        PublishingQueueItem.ensure_queued!(podcast)
                        PublishingPipelineState.attempt!(podcast, perform_later: false)
                      rescue
                        nil
                      end

                      log = lines.find { |l| l["msg"] == "Apple asset processing timeout" }
                      assert log.present?, "Expected log for #{duration}s duration"
                      assert_equal level, log["level"], "Expected level #{level} for #{duration}s duration"

                      assert_equal ["created", "started", "error_integration", "retry"], PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.order(:id).pluck(:status)
                    end
                  end
                end
              end
            end
          end
        end

        it "ends in a terminal retry state if the apple publishing times out" do
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled

          private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise Apple::AssetStateTimeoutError.new([]) }) do
            podcast.stub(:feeds, [private_feed]) do
              PublishingPipelineState.attempt!(feed.podcast, perform_later: false)

              assert_equal ["created", "started", "error_integration", "retry"], PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.order(id: :asc).pluck(:status)
            end
          end
        end

        it "does not raise an error if the apple publishing fails and apple sync does not block rss publishing" do
          stub_request(:get, /#{ENV["PODPING_HOST"]}/).to_return(status: 200)
          stub_request(:post, /pubsubhubbub/).to_return(status: 204)
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled
          apple_feed.delegated_delivery_config.update!(sync_blocks_rss: false)
          feed.reload

          PublishFeedJob.stub(:s3_client, stub_client) do
            private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise "some apple error" }) do
              feed.podcast.stub(:feeds, [podcast.public_feed, private_feed, feed]) do
                # no error raised
                PublishingPipelineState.attempt!(feed.podcast, perform_later: false)
                assert_equal ["created", "started", "error_integration", "published_rss", "published_rss", "published_rss", "complete"].sort, PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.pluck(:status).sort
              end
            end
          end
        end

        it "raises an error and blocks RSS when non-timeout error occurs with sync_blocks_rss enabled" do
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled
          apple_feed.delegated_delivery_config.update!(sync_blocks_rss: true)

          private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise StandardError.new("some apple error") }) do
            podcast.stub(:feeds, [private_feed]) do
              assert_raises(StandardError) { PublishingPipelineState.attempt!(feed.podcast, perform_later: false) }

              assert_equal ["created", "started", "error_integration", "error"], PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.order(id: :asc).pluck(:status)
            end
          end
        end

        it "does not raise when timeout occurs with sync_blocks_rss disabled" do
          stub_request(:get, /#{ENV["PODPING_HOST"]}/).to_return(status: 200)
          stub_request(:post, /pubsubhubbub/).to_return(status: 204)
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled
          apple_feed.delegated_delivery_config.update!(sync_blocks_rss: false)
          feed.reload

          PublishFeedJob.stub(:s3_client, stub_client) do
            private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise Apple::AssetStateTimeoutError.new([]) }) do
              feed.podcast.stub(:feeds, [podcast.public_feed, private_feed, feed]) do
                # no error raised, continues to RSS
                PublishingPipelineState.attempt!(feed.podcast, perform_later: false)
                assert_equal ["created", "started", "error_integration", "published_rss", "published_rss", "published_rss", "complete"].sort, PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.pluck(:status).sort
              end
            end
          end
        end

        it "logs timeout even when sync_blocks_rss is disabled" do
          stub_request(:get, /#{ENV["PODPING_HOST"]}/).to_return(status: 200)
          stub_request(:post, /pubsubhubbub/).to_return(status: 204)
          assert apple_feed.delegated_delivery_config.present?
          assert apple_feed.delegated_delivery_config.publish_enabled
          apple_feed.delegated_delivery_config.update!(sync_blocks_rss: false)
          feed.reload

          PublishFeedJob.stub(:s3_client, stub_client) do
            episode1.stub(:measure_asset_processing_duration, 2000) do
              episode2.stub(:measure_asset_processing_duration, nil) do
                private_feed.stub(:publish_integration!, ->(_integration, heartbeat:) { raise Apple::AssetStateTimeoutError.new(episodes) }) do
                  feed.podcast.stub(:feeds, [podcast.public_feed, private_feed, feed]) do
                    lines = capture_json_logs do
                      PublishingQueueItem.ensure_queued!(podcast)
                      PublishingPipelineState.attempt!(feed.podcast, perform_later: false)
                    end

                    # Should log the error even though sync_blocks_rss is disabled
                    log = lines.find { |l| l["msg"] == "Apple asset processing timeout" }
                    assert log.present?, "AssetStateTimeoutError should be logged even when sync_blocks_rss is disabled"
                    assert_equal [episode1.feeder_id, episode2.feeder_id], log["episode_ids"]
                    assert_equal 2000, log["asset_wait_duration"]

                    # But should still continue to RSS
                    assert_equal ["created", "started", "error_integration", "published_rss", "published_rss", "published_rss", "complete"].sort, PublishingPipelineState.where(podcast: feed.podcast).latest_pipelines.pluck(:status).sort
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
