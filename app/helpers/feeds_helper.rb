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

  # No delivery, this feed's own show (once it's saved), then each public
  # feed's show. Feed options carry the link the form displays.
  def apple_delivery_options(settings)
    options = [[t("feeds.form_apple_settings.deliveries.none"), ""]]
    options << [apple_own_delivery_label(settings), Apple::FeedSettings::OWN] if settings.own_available?
    settings.mappable_bindings.each do |binding|
      label = t("feeds.form_apple_settings.deliveries.mapped", feed: binding.feed.label, show_id: binding.apple_show_id)
      data = {feed_url: podcast_feed_path(binding.feed.podcast_id, binding.feed)}
      options << [label, binding.id.to_s, {data: data}]
    end
    options
  end

  def apple_own_delivery_label(settings)
    if settings.connection_was.present?
      t("feeds.form_apple_settings.deliveries.own_connected", show_id: settings.connection_was)
    else
      t("feeds.form_apple_settings.deliveries.own_new")
    end
  end

  def youtube_credential_options(settings)
    settings.credentials.map do |credential|
      title = credential.channel_title.presence || credential.channel_id
      label = credential.revoked? ? t("feeds.form_youtube_settings.channels.revoked", title: title) : title
      [label, credential.id.to_s]
    end
  end

  # The saved and selected playlists stay selectable when YouTube's list lacks them.
  def youtube_playlist_options(settings, playlists)
    choices = playlists.map do |playlist|
      label = playlist.podcast ? t("feeds.form_youtube_settings.playlists.podcast", title: playlist.title) : playlist.title
      [label, playlist.id]
    end
    saved = {settings.playlist_id_was => settings.playlist_title_was}
    youtube_kept_options(choices, [settings.playlist_id_was, settings.playlist_id], saved)
  end

  def youtube_category_options(settings, categories)
    youtube_kept_options(categories.dup, [settings.category_id_was, settings.category_id])
  end

  def youtube_kept_options(choices, values, labels = {})
    values.compact_blank.uniq.each do |value|
      choices.prepend([labels[value].presence || value, value]) unless choices.any? { |_, id| id == value }
    end
    choices
  end

  def youtube_setting_options(setting, values)
    values.map { |value| [t("feeds.form_youtube_settings.#{setting}.#{value}"), value] }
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
