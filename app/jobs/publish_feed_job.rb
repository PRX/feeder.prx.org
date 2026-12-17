require "builder"

class PublishFeedJob < ApplicationJob
  queue_as :feeder_publishing

  include PodcastsHelper

  attr_accessor :podcast, :episodes, :rss, :put_object, :copy_object

  def perform(podcast, pub_item)
    Rails.logger.tagged("publish-feed-job:#{podcast.id}") { perform_publish(podcast, pub_item) }
  end

  def perform_publish(podcast, pub_item)
    set_job_id_on_publishing_item(podcast)

    # Consume the SQS message, return early, if we have racing threads trying to
    # grab the current publishing pipeline.
    return :null if null_publishing_item?(podcast, pub_item)
    return :mismatched if mismatched_publishing_item?(podcast, pub_item)

    Rails.logger.info("Starting publishing pipeline via PublishFeedJob", {podcast_id: podcast.id, publishing_queue_item_id: pub_item.id})

    PublishingPipelineState.start!(podcast)

    # Publish each integration for each feed (e.g. apple, megaphone), then
    # stage Apple HLS video before any RSS is rendered
    podcast.feeds.each do |feed|
      feed.integration_types.each { |integration| publish_integration(podcast, feed, integration) }
      publish_apple_hls(podcast, feed)
      publish_youtube(podcast, feed)
    end

    # After integrations, publish RSS, if appropriate
    podcast.feeds.each { |feed| publish_rss(podcast, feed) }

    PublishingPipelineState.complete!(podcast)
  # Top-level error handling, capping the entire pipeline's error status
  # Intermediate errors are handled by publish_integration and publish_rss
  rescue Apple::RetryPublishingError
    # Terminal state: retry
    PublishingPipelineState.retry!(podcast)
  rescue => e
    # Terminal state: error
    PublishingPipelineState.error!(podcast)
    Rails.logger.error(e.message, {podcast_id: podcast.id})
    raise e
  ensure
    PublishingPipelineState.settle_remaining!(podcast)
  end

  def publish_integration(podcast, feed, integration)
    return unless feed.publish_integration?(integration)

    config = feed.integration_config(integration)
    context = {feed_id: feed.id, integration: integration}
    tags = ["integration:#{integration}", "feed:#{feed.id}"]

    Rails.logger.tagged(*tags) do
      Rails.logger.info("Starting integration feed publish", context)
      res = feed.publish_integration!(integration)
      PublishingPipelineState.publish_integration!(podcast)
      Rails.logger.info("Completed integration feed publish", context)
      res
    rescue Apple::AssetStateTimeoutError => e
      # Apple timeout errors indicate the async publishing job is still in progress
      # We always mark the integration as errored in the pipeline state
      PublishingPipelineState.error_integration!(podcast)

      # Log at the error's specified level (INFO, WARN, or ERROR)
      e.log_error!

      if config.sync_blocks_rss
        raise Apple::RetryPublishingError.new(e.message)
      else
        Rails.logger.info("Apple publishing timed out, continuing to RSS", context)
      end
    rescue => e
      Rails.logger.error("Integration feed publish failed", context.merge(error: e))
      PublishingPipelineState.error_integration!(podcast)

      # Without sync_blocks_rss, swallow the error so RSS publishing proceeds
      raise e if config.sync_blocks_rss
    end
  end

  def publish_apple_hls(podcast, feed)
    return unless feed.publish_apple_hls?

    show_feed_binding = feed.apple_show_feed_binding
    context = {feed_id: feed.id, apple_show_id: show_feed_binding.apple_show_id}

    Rails.logger.tagged("apple-hls", "feed:#{feed.id}") do
      unless show_feed_binding.hls_config.refresh_eligibility!
        Rails.logger.info("Skipping Apple HLS publish, Apple has not enabled video for the show", context)
        next
      end

      Rails.logger.info("Starting Apple HLS publish", context)
      assets = Apple::HlsAlternateAssetPublisher.publish!(show_feed_binding: show_feed_binding, episodes: feed.rss_episodes)
      failed = assets.count(&:error?)

      if failed.positive?
        Rails.logger.error("Apple HLS publish had episode failures", context.merge(failed: failed))
      else
        Rails.logger.info("Completed Apple HLS publish", context)
      end
    rescue => e
      Rails.logger.error("Apple HLS publish failed", context.merge(error: e))
      PublishingPipelineState.error_integration!(podcast)
    end
  end

  # Uploads run in their own jobs and YouTube takes time to process them, so
  # like an Apple timeout, unfinished videos mark the integration as errored
  # and the pipeline's retry comes back for them.
  def publish_youtube(podcast, feed)
    return unless feed.publish_youtube?

    context = {feed_id: feed.id, youtube_channel_id: feed.youtube_channel_feed_binding.channel_id}

    Rails.logger.tagged("youtube", "feed:#{feed.id}") do
      Rails.logger.info("Starting YouTube publish", context)
      publisher = Youtube::Publisher.new(feed)
      videos = publisher.publish!
      unfinished = publisher.unfinished

      if unfinished.any?
        Rails.logger.info("YouTube publish has unfinished videos", context.merge(videos: videos.size, unfinished: unfinished.size))
        PublishingPipelineState.error_integration!(podcast)
      else
        Rails.logger.info("Completed YouTube publish", context.merge(videos: videos.size))
      end
    rescue => e
      Rails.logger.error("YouTube publish failed", context.merge(error: e))
      PublishingPipelineState.error_integration!(podcast)
    end
  end

  def publish_rss(podcast, feed)
    rss_builder = save_file(podcast, feed)
    after_publish_rss(podcast, feed, rss_builder.episodes)
    PublishingPipelineState.publish_rss!(podcast)
    rss_builder
  rescue => e
    PublishingPipelineState.error_rss!(podcast)
    raise e
  end

  def after_publish_rss(podcast, feed, episodes)
    if feed.default?
      update_first_publish_episodes(first_publish_episodes(episodes))
    end
    notify_rss_published(podcast, feed)
  end

  def save_file(podcast, feed, options = {})
    rss = FeedBuilder.new(podcast, feed)
    opts = default_options.merge(options)
    opts[:body] = rss.to_feed_xml
    opts[:bucket] = s3_bucket
    opts[:key] = feed.path
    @put_object = s3_client.put_object(opts)
    rss
  end

  def first_publish_episodes(episodes)
    Episode.first_publish.where(id: episodes)
  end

  def update_first_publish_episodes(episodes)
    if episodes.count > 10
      episodes.update_all(first_rss_published_at: DateTime.now)
    else
      episodes.each do |episode|
        episode.update(first_rss_published_at: DateTime.now)
        episode.head_request
      end
    end
  end

  def default_options
    {
      content_type: "application/rss+xml; charset=UTF-8",
      cache_control: "max-age=60"
    }
  end

  def null_publishing_item?(podcast, pub_item)
    current_pub_item = PublishingQueueItem.current_unfinished_item(podcast)

    null_pub_item = pub_item.nil? || current_pub_item.nil?

    if null_pub_item
      Rails.logger.info("Null publishing_queue_item in PublishFeedJob", {
        podcast_id: podcast.id,
        incoming_publishing_item_id: pub_item&.id,
        current_publishing_item_id: current_pub_item&.id
      })
    end
  end

  def mismatched_publishing_item?(podcast, pub_item)
    current_pub_item = PublishingQueueItem.current_unfinished_item(podcast)

    mismatch = pub_item != current_pub_item

    if mismatch
      Rails.logger.info("Mismatched publishing_queue_item in PublishFeedJob", {
        podcast_id: podcast.id,
        incoming_publishing_item_id: pub_item&.id,
        current_publishing_item_id: current_pub_item&.id
      })
    end

    mismatch
  end

  private

  def set_job_id_on_publishing_item(podcast)
    current_pub_item = PublishingQueueItem.current_unfinished_item(podcast)

    return unless current_pub_item && current_pub_item.job_id.nil?

    current_pub_item.update!(job_id: job_id)
  end
end
