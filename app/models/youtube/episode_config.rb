# frozen_string_literal: true

module Youtube
  # What an episode's video is given on YouTube, where that differs from the
  # episode itself. It applies on every channel the episode is published to.
  class EpisodeConfig < ApplicationRecord
    # What a form showed for the description when the episode had none of
    # its own in plain text
    attr_accessor :offered_description

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_config

    # Left blank, the episode's own is used
    normalizes :description, with: ->(description) { description.gsub("\r\n", "\n").strip.presence }

    # Left blank, the feed's are used. Playlists are a channel's, so they are
    # kept by channel id.
    normalizes :privacy_status, :category_id, with: ->(value) { value.to_s.strip.presence }
    normalizes :playlist_ids, with: ->(ids) { ids.to_h.transform_values { |id| id.to_s.strip }.compact_blank }, apply_to_nil: true

    before_validation :follow_episode

    validates :episode_id, uniqueness: true
    validates :privacy_status, inclusion: {in: Youtube::Config::PRIVACY_STATUSES}, allow_nil: true
    validates :description, format: {without: Youtube::Metadata::FORBIDDEN, message: :forbidden_characters}
    validate :description_must_fit

    # The playlist chosen for the episode's video on a channel
    def playlist_id(channel_id)
      playlist_ids[channel_id].presence
    end

    # The episode's own description as plain text, which a form starts from
    def default_description
      defaults.default_description.gsub("\r\n", "\n").strip
    end

    private

    # A description saved as it was offered goes on following the episode,
    # even where the same save changes the episode's own
    def follow_episode
      self.description = nil if [default_description, offered_description.to_s.gsub("\r\n", "\n").strip].include?(description)
    end

    # The description takes its footer from the feed the video is published from
    def defaults
      @defaults ||= Youtube::Metadata.new(episode, episode.youtube_feeds.first || episode.podcast.default_feed)
    end

    def description_must_fit
      max = Youtube::Metadata::MAX_DESCRIPTION_BYTES
      errors.add(:description, :too_long, count: max) if description.to_s.bytesize > max
    end
  end
end
