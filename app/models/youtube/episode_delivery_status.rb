# frozen_string_literal: true

module Youtube
  # How far an episode's video has got on a channel. Each change adds a row,
  # so the latest one is where it stands now.
  class EpisodeDeliveryStatus < Integrations::EpisodeDeliveryStatus
    validates :youtube_channel_id, presence: true

    def self.sti_name
      "youtube"
    end

    def self.current(episode, channel_id:)
      where(episode_id: episode.id, youtube_channel_id: channel_id).order(created_at: :desc, id: :desc).first
    end

    def self.current_or_default(episode, channel_id:)
      current(episode, channel_id: channel_id) || default_status(episode, channel_id: channel_id)
    end

    def self.default_status(episode, channel_id:)
      new(episode: episode, youtube_channel_id: channel_id)
    end

    def self.update_status(episode, attrs, channel_id:)
      new_status = current(episode, channel_id: channel_id)&.dup || default_status(episode, channel_id: channel_id)
      new_status.assign_attributes(attrs.merge(youtube_channel_id: channel_id))
      new_status.save!
      episode.episode_delivery_statuses.reset
      new_status
    end

    def self.delete_status(episode, channel_id:)
      where(episode_id: episode.id, youtube_channel_id: channel_id).delete_all
      episode.episode_delivery_statuses.reset
    end

    # The latest status of each of the episodes, in one query
    def self.latest(episode_ids, channel_id:)
      where(episode_id: episode_ids, youtube_channel_id: channel_id)
        .select("DISTINCT ON (episode_id) #{table_name}.*")
        .reorder(:episode_id, created_at: :desc, id: :desc)
    end

    # YouTube has the whole file, and hasn't said yet that it is processed
    def processing?
      uploaded? && !asset_processing_attempts.nil?
    end

    # The video is of the file the episode has now. A break can move without
    # the file changing, so media versions don't decide this.
    def has_media_version?
      source_url.present? && source_url == episode.youtube_source&.url
    end
  end
end
