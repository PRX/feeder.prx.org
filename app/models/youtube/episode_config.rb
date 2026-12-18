# frozen_string_literal: true

module Youtube
  # What an episode's video is given on YouTube, where that differs from the
  # episode itself and from its feed's defaults (Youtube::Config). It applies
  # on every channel the episode is published to.
  class EpisodeConfig < ApplicationRecord
    # Declared for each video. Left nil, the feed's default stands.
    DECLARATIONS = %i[made_for_kids contains_synthetic_media paid_product_placement].freeze

    # What a form showed for the title and description when the episode had
    # none of its own for YouTube
    attr_accessor :offered_title, :offered_description

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_config

    # The image a video shows. With none, YouTube picks a frame of the video.
    enum :thumbnail_source, {none: "none", episode_image: "episode_image", upload: "upload"}, prefix: :thumbnail, validate: true

    # Left blank, the episode's own are used
    normalizes :title, with: ->(title) { title.squish.presence }
    normalizes :description, with: ->(description) { description.gsub("\r\n", "\n").strip.presence }

    before_validation :follow_episode

    validates :episode_id, uniqueness: true
    validates :title, length: {maximum: Youtube::Metadata::MAX_TITLE_CHARS}
    validates :title, :description, format: {without: Youtube::Metadata::FORBIDDEN, message: :forbidden_characters}
    validate :description_must_fit

    # The image the episode's videos are to show, once it is processed and
    # only if it is one YouTube takes
    def thumbnail
      image =
        if thumbnail_episode_image?
          episode.ready_image
        elsif thumbnail_upload?
          episode.ready_youtube_thumbnail
        end

      image if Youtube::Thumbnail.usable?(image)
    end

    # Changes when the image does
    def thumbnail_digest
      image = thumbnail
      Digest::SHA256.hexdigest(image.url) if image
    end

    # What the episode itself gives YouTube, which a form starts from
    def default_title
      defaults.default_title.squish
    end

    def default_description
      defaults.default_description.gsub("\r\n", "\n").strip
    end

    private

    # Details saved as they were offered go on following the episode, even
    # where the same save changes the episode's own
    def follow_episode
      self.title = nil if [default_title, offered_title.to_s.squish].include?(title)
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
