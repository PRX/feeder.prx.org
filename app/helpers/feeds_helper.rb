module FeedsHelper
  # The saved and selected shows stay selectable while Apple's list excludes them.
  def apple_connection_options(settings, shows)
    choices = shows.map do |show|
      label = show[:title] ? t("feeds.form_apple_settings.connections.show", title: show[:title], show_id: show[:id]) : show[:id]
      [label, show[:id]]
    end
    [settings.connection_was, settings.connection].compact_blank.uniq.each do |show_id|
      choices.prepend([show_id, show_id]) unless choices.any? { |_, value| value == show_id }
    end
    choices
  end

  # First step, picks none, own show, or a public feed's show
  def apple_delivery_options(settings)
    options = [[t("feeds.form_apple_settings.deliveries.none"), ""]]
    options << [apple_own_delivery_label(settings), Apple::FeedSettings::OWN] if settings.own_available?
    options << [t("feeds.form_apple_settings.deliveries.mapped_route"), Apple::FeedSettings::MAPPED] if settings.mappable_bindings.any?
    options
  end

  # Second step, each option carries the feed link the form displays
  def apple_mapped_delivery_options(settings)
    settings.mappable_bindings.map do |binding|
      label = t("feeds.form_apple_settings.deliveries.mapped", feed: binding.feed.label, show_id: binding.apple_show_id)
      data = {feed_url: podcast_feed_path(binding.feed.podcast_id, binding.feed)}
      [label, binding.id.to_s, {data: data}]
    end
  end

  def apple_own_delivery_label(settings)
    if settings.connection_was.present?
      t("feeds.form_apple_settings.deliveries.own_connected", show_id: settings.connection_was)
    else
      t("feeds.form_apple_settings.deliveries.own_new")
    end
  end

  def episode_offset_options
    I18n.t("feeds.helper.episode_offset_options").invert.to_a
  end

  def audio_format_options
    AudioFormatValidator::FORMATS.map do |value|
      [I18n.t(value, scope: [:feeds, :helper, :audio_format_options]), value]
    end
  end

  def audio_bitrate_options
    AudioFormatValidator::BIT_RATES.map do |value|
      [I18n.t(value, scope: [:feeds, :helper, :audio_bitrate_options]), value]
    end
  end

  def audio_bitdepth_options
    AudioFormatValidator::BIT_DEPTHS.map do |value|
      [I18n.t(value, scope: [:feeds, :helper, :audio_bitdepth_options]), value]
    end
  end

  def audio_channel_options
    AudioFormatValidator::CHANNELS.map do |value|
      [I18n.t(value, scope: [:feeds, :helper, :audio_channel_options]), value]
    end
  end

  def audio_sample_options
    AudioFormatValidator::SAMPLE_RATES.map do |value|
      [I18n.t(value, scope: [:feeds, :helper, :audio_sample_options]), value]
    end
  end

  def feed_tokens_destroy_params(form)
    params = {}
    params["#{form.object_name}[id]"] = form.object.id
    params["#{form.object_name}[_destroy]"] = "1"

    params
  end

  def display_bitrate(feed)
    %w[mp3 mp4].include?(feed.try(:audio_format).try(:[], :f)) ? "" : "d-none"
  end

  def display_bitdepth(feed)
    %w[wav flac].include?(feed.try(:audio_format).try(:[], :f)) ? "" : "d-none"
  end

  def display_audio_format(feed)
    feed.audio_format.blank? ? "d-none" : ""
  end

  def feed_destroy_image_path(feed, form)
    if feed.new_record?
      new_podcast_feed_path feed.podcast, uploads_destroy_params(form)
    else
      podcast_feed_path feed.podcast, feed, uploads_destroy_params(form)
    end
  end

  def feed_retry_image_path(feed, form)
    if feed.new_record?
      new_podcast_feed_path feed.podcast, uploads_retry_params(form)
    else
      podcast_feed_path feed.podcast, feed, uploads_retry_params(form)
    end
  end

  def megaphone_feed?(feed)
    feed.type == "Feeds::MegaphoneFeed"
  end
end
