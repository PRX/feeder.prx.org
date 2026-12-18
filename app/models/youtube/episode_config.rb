# frozen_string_literal: true

module Youtube
  # What an episode's video is given on YouTube, where that differs from the
  # episode itself and from its feed's defaults (Youtube::Config). It applies
  # on every channel the episode is published to.
  class EpisodeConfig < ApplicationRecord
    # Declared for each video. Left nil, the feed's default stands.
    DECLARATIONS = %i[made_for_kids contains_synthetic_media paid_product_placement notify_subscribers].freeze

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_config

    # Left blank, the episode's own are used
    normalizes :title, with: ->(title) { title.squish.presence }
    normalizes :description, with: ->(description) { description.gsub("\r\n", "\n").strip.presence }

    validates :episode_id, uniqueness: true
    validates :title, length: {maximum: Youtube::Metadata::MAX_TITLE_CHARS}
    validates :title, :description, format: {without: Youtube::Metadata::FORBIDDEN, message: :forbidden_characters}
    validate :description_must_fit

    private

    def description_must_fit
      max = Youtube::Metadata::MAX_DESCRIPTION_BYTES
      errors.add(:description, :too_long, count: max) if description.to_s.bytesize > max
    end
  end
end
