# frozen_string_literal: true

module Youtube
  # Brings a feed's videos on YouTube in line with its episodes. The
  # publishing pipeline starts it when it finds videos with work left, and
  # comes back to see what is still unfinished.
  class PublishJob < ApplicationJob
    queue_as :feeder_publishing

    def perform(feed)
      return unless feed.publish_youtube?

      context = {feed_id: feed.id, youtube_channel_id: feed.youtube_channel_feed_binding.channel_id}

      Rails.logger.tagged("youtube", "feed:#{feed.id}") do
        # the pipeline starts a job on each run, and one at a time is enough
        ran = feed.with_youtube_publish_lock { publish(feed, context) }
        Rails.logger.info("YouTube publish is already running", context) unless ran
      end
    end

    private

    def publish(feed, context)
      Rails.logger.info("Starting YouTube publish", context)
      publisher = Youtube::Publisher.new(feed)
      videos = publisher.publish!
      Rails.logger.info("Completed YouTube publish", context.merge(videos: videos.size, unfinished: publisher.unfinished.size))
    end
  end
end
