module Youtube
  # Podcasts that can publish to YouTube in production. Until Google verifies
  # the app, every Google account that connects counts against a 100 user cap.
  PILOT_PODCAST_IDS = [].freeze

  def self.table_name_prefix
    "youtube_"
  end

  def self.configured?
    ENV["YOUTUBE_CLIENT_ID"].present? && ENV["YOUTUBE_CLIENT_SECRET"].present?
  end

  def self.enabled_for?(podcast_id)
    return false unless configured?

    Rails.env.production? ? pilot_podcast_ids.include?(podcast_id) : true
  end

  def self.pilot_podcast_ids
    PILOT_PODCAST_IDS
  end
end
