# frozen_string_literal: true

module Youtube
  # Raised to the publishing pipeline while a feed's videos have work left,
  # which Youtube::PublishJob is doing. Like an Apple timeout, it has the
  # pipeline come back.
  class DeliveryUnfinishedError < RuntimeError
    # How long videos go unfinished before it is worth a look
    SLOW_THRESHOLD = 1.hour.to_i
    STUCK_THRESHOLD = 6.hours.to_i

    attr_reader :episodes, :wait_duration

    def initialize(episodes)
      @episodes = episodes
      since = episodes.filter_map(&:undelivered_since).min
      @wait_duration = since ? (Time.now.utc - since) : 0
      super("Unfinished: Episodes: #{episode_ids}, Wait Duration: #{wait_duration}")
    end

    def episode_ids
      episodes.map { |episode| episode.feeder_episode.id }
    end

    def podcast_id
      episodes.first&.feeder_episode&.podcast_id
    end

    def log_error!
      Rails.logger.send(
        log_level,
        "YouTube videos unfinished",
        {
          podcast_id: podcast_id,
          episode_ids: episode_ids,
          wait_duration: wait_duration
        }
      )
    end

    def log_level
      if wait_duration >= STUCK_THRESHOLD
        :error
      elsif wait_duration >= SLOW_THRESHOLD
        :warn
      else
        :info
      end
    end
  end
end
