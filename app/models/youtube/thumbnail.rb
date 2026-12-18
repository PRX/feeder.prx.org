# frozen_string_literal: true

module Youtube
  # An episode's preview image, which is the thumbnail of its videos on
  # YouTube. It is uploaded apart from the episode's cover image, processed
  # like it, and kept to what YouTube takes as a thumbnail.
  class Thumbnail < ApplicationRecord
    include ImageFile

    FORMATS = %w[jpeg png].freeze
    MIN_WIDTH = 640
    MAX_BYTES = 50.megabytes

    belongs_to :episode, -> { with_deleted }, class_name: "::Episode", inverse_of: :youtube_thumbnails
    delegate :podcast, to: :episode, allow_nil: true

    validates :format, inclusion: {in: FORMATS}, if: :status_complete?
    validates :width, numericality: {greater_than_or_equal_to: MIN_WIDTH}, if: :status_complete?
    validates :size, numericality: {less_than_or_equal_to: MAX_BYTES}, if: :status_complete?

    # Changes when the image does
    def digest
      Digest::SHA256.hexdigest(url)
    end

    def destination_path
      "#{episode.path}/#{image_path}"
    end

    def published_url
      "#{episode.base_published_url}/#{image_path}" if episode
    end

    def image_path
      "youtube/#{guid}/#{file_name}"
    end

    def alt_text
      "YouTube thumbnail for #{episode&.title}"
    end

    # The pipeline sets a processed thumbnail on the episode's videos
    def publish!
      podcast&.publish! if status_complete? && status_previously_changed?
    end

    def replace_resources!
      self.class.where(episode_id: episode_id).where.not(id: id).touch_all(:replaced_at, :deleted_at)
    end
  end
end
