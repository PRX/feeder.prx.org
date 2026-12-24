class Feeds::MegaphoneFeed < Feed
  DEFAULT_LABEL = "Megaphone Integration"
  DEFAULT_AUDIO_FORMAT = {f: "mp3", b: 128, c: 2, s: 44100}.with_indifferent_access
  # Default duration to publish early on megaphone
  DEFAULT_OFFSET = 30.minutes.freeze

  has_one :megaphone_config, class_name: "::Megaphone::Config", dependent: :destroy, autosave: true, validate: true, inverse_of: :feed

  validate :must_have_token, :audio_format_must_be_mp3

  validates_presence_of :audio_format, :slug, :tokens

  before_validation :set_tokens

  alias_method :config, :megaphone_config

  accepts_nested_attributes_for :megaphone_config, allow_destroy: true, reject_if: :all_blank

  def paranoia_destroy_attributes
    {
      deleted_at: current_time_from_proper_timezone,
      slug: "#{slug}-#{Time.now.to_i}"
    }
  end

  def must_have_token
    if tokens.blank?
      errors.add(:tokens, "must have a token")
    end
  end

  def audio_format_must_be_mp3
    if audio_format.present? && audio_format[:f] != "mp3"
      errors.add(:audio_format, "must be mp3")
    end
  end

  def self.model_name
    Feed.model_name
  end

  def integration_types
    super + [:megaphone]
  end

  def integration_config(integration)
    (integration == :megaphone) ? megaphone_config : super
  end

  def label
    default? ? super : I18n.t("helpers.label.feed.labels.megaphone")
  end

  def integration_episode(episode, integration)
    (integration == :megaphone) ? episode.megaphone_episode : super
  end

  def integration_episode?(episode, integration)
    (integration == :megaphone) ? feed_episode?(episode) : super
  end

  def set_defaults
    self.slug ||= "prx-#{SecureRandom.uuid}"
    self.label ||= DEFAULT_LABEL
    self.audio_format ||= DEFAULT_AUDIO_FORMAT
    self.episode_offset_seconds = DEFAULT_OFFSET if episode_offset_seconds.nil?
    self.include_zones ||= []
    self.private = true

    super
  end

  def set_tokens
    self.tokens = [FeedToken.new(label: DEFAULT_LABEL)] if tokens.empty?
  end

  def publish_integration?(integration)
    (integration == :megaphone) ? publish_to_megaphone? : super
  end

  def publish_integration!(integration, heartbeat: nil)
    return super unless integration == :megaphone

    ::Megaphone::Publisher.new(self, heartbeat: heartbeat).publish! if publish_integration?(integration)
  end

  def publish_to_megaphone?
    valid? && persisted? && config&.publish_to_megaphone?
  end

  def mark_as_not_delivered!(episode)
    Megaphone::EpisodeDeliveryStatus.current_or_default(episode).mark_as_not_delivered!
  end

  def advertising_tag_options
    return [] unless persisted? && config.valid?
    Megaphone::OrganizationTag.list_by_feed(self).map do |tag|
      [tag.label, tag.value]
    end
  rescue => e
    logger.error("Error fetching advertising tags for feed #{id}", error: e)
    # keep saved tags selectable, so saving the form doesn't clear them
    (config&.advertising_tags || []).map { |tag| [tag, tag] }
  end
end
