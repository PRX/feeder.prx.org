# An image to show for an episode's video before it plays: its poster in a
# feed, and its thumbnail on YouTube. It is uploaded apart from the episode's
# cover image, processed like it, and kept to what YouTube takes as a thumbnail.
class EpisodePreviewImage < ApplicationRecord
  include ImageFile

  FORMATS = %w[jpeg png].freeze
  MIN_WIDTH = 640
  MAX_BYTES = 50.megabytes

  belongs_to :episode, -> { with_deleted }, inverse_of: :preview_images
  delegate :podcast, to: :episode, allow_nil: true

  validates :format, inclusion: {in: FORMATS}, if: :status_complete?
  validates :width, numericality: {greater_than_or_equal_to: MIN_WIDTH}, if: :status_complete?
  validates :size, numericality: {less_than_or_equal_to: MAX_BYTES}, if: :status_complete?

  # Changes when the image does
  def digest
    Digest::SHA256.hexdigest(url)
  end

  # as css writes it, e.g. "16/9"
  def aspect_ratio
    return unless width.to_i.positive? && height.to_i.positive?

    divisor = width.gcd(height)
    "#{width / divisor}/#{height / divisor}"
  end

  def destination_path
    "#{episode.path}/#{image_path}"
  end

  def published_url
    "#{episode.base_published_url}/#{image_path}" if episode
  end

  def image_path
    "preview/#{guid}/#{file_name}"
  end

  def alt_text
    "Preview image for #{episode&.title}"
  end

  # The pipeline writes a processed image to feeds, and sets it on the episode's videos
  def publish!
    podcast&.publish! if status_complete? && status_previously_changed?
  end

  def replace_resources!
    self.class.where(episode_id: episode_id).where.not(id: id).touch_all(:replaced_at, :deleted_at)
  end
end
