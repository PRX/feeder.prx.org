require "text_sanitizer"

module EpisodesHelper
  def episode_metadata_active?
    controller_name == "episodes" && (action_name == "edit" || action_name == "update")
  end

  def episode_itunes_type_options
    Episode::VALID_ITUNES_TYPES.map { |val| [I18n.t("helpers.label.episode.itunes_types.#{val}"), val] }
  end

  # inherit follows the podcast, whose own value is named
  def episode_explicit_options(episode)
    podcast_value = I18n.t("helpers.label.podcast.explicits.#{episode.podcast.explicit}")

    ["inherit"].concat(Podcast::VALID_EXPLICITS).map do |val|
      [I18n.t("helpers.label.episode.explicit_options.#{val}", podcast_value: podcast_value), val]
    end
  end

  # blank follows the podcast, whose own answer is named
  def episode_declaration_options(episode, declaration)
    podcast = episode.podcast&.public_send(declaration)
    inherit = I18n.t("helpers.label.episode.declarations.inherit", podcast_value: I18n.t("helpers.label.podcast.declarations.#{podcast.nil? ? "undeclared" : podcast}"))

    [[inherit, ""], [I18n.t("helpers.label.podcast.declarations.true"), "true"], [I18n.t("helpers.label.podcast.declarations.false"), "false"]]
  end

  # Delivery status of the episode in each feed delivering it through the
  # integration, keyed by feed. Empty when no feed does.
  def episode_integration_statuses(episode, integration)
    episode.integration_feeds(integration).index_with { |feed| feed_integration_status(episode, integration, feed) }
  end

  def episode_integration_placeholder_status(episode)
    episode.draft? ? "draft" : "not_publishable"
  end

  def episode_integration_updated_at(episode, integration, feed)
    integration_episode = feed.integration_episode(episode, integration)
    return episode.updated_at unless integration_episode

    integration_episode.sync_log&.updated_at ||
      integration_episode.delivery_status&.created_at ||
      episode.updated_at
  end

  def apple_hls_ui_enabled?(podcast_id)
    if Rails.env.production?
      [284, 9003, 12138, 16462].include?(podcast_id)
    else
      true
    end
  end

  def youtube_ui_enabled?(podcast_id)
    Youtube.enabled_for?(podcast_id)
  end

  # Public feeds of the episode with Apple HLS video turned on.
  def episode_apple_hls_feeds(episode)
    return [] unless apple_hls_ui_enabled?(episode&.podcast_id)

    episode.feeds.select do |feed|
      feed.publish_apple_hls? && (episode.video? || Apple::HlsAlternateAssetPublisher.asset_for(episode, feed: feed))
    end
  end

  # The episode's video on each of its feeds' YouTube channels
  def episode_youtube_statuses(episode)
    return [] unless youtube_ui_enabled?(episode&.podcast_id)

    Youtube::EpisodeStatus.for_episode(episode)
  end

  # Whether the episode has details of its own to give YouTube
  def episode_youtube_settings?(episode)
    episode.persisted? && youtube_ui_enabled?(episode.podcast_id) && episode.video_media? &&
      episode.podcast.feeds.joins(:youtube_config).exists?
  end

  # YouTube's terms set the wording, where it is shown, and the address it
  # gives on a mobile device (API Services Terms of Service, 9.1)
  def youtube_upload_notice
    mobile = request.user_agent.to_s.match?(/Mobi/i)
    t("youtube.upload_notice_html", url: mobile ? "http://m.youtube.com/terms" : "https://www.youtube.com/t/terms")
  end

  # Whether a video uploaded for the episode goes on to YouTube, which has
  # the user certify what they upload
  def episode_youtube_upload_notice?(episode)
    youtube_ui_enabled?(episode.podcast_id) && (episode.medium_video? || episode.medium_passthru?) && episode.youtube_feeds.any?
  end

  # Whether the episode goes to a YouTube channel, with options of its own
  # to choose there
  def episode_youtube_card?(episode)
    episode_youtube_settings?(episode) && episode.youtube_feeds.any?
  end

  # blank follows the episode's feeds, whose own setting is named where they agree
  def episode_youtube_inherit_option(values)
    values = values.uniq
    label = values.one? ? t("episodes.form_youtube.inherit_value", value: values.first.presence || t("episodes.form_youtube.none")) : t("episodes.form_youtube.inherit")

    [label, ""]
  end

  def episode_youtube_privacy_options(episode)
    labels = Youtube::Config::PRIVACY_STATUSES.index_with { |status| t("feeds.form_youtube_settings.privacy_status.#{status}") }
    feeds = episode.youtube_feeds.map { |feed| labels[feed.youtube_config.privacy_status] }

    [episode_youtube_inherit_option(feeds)] + labels.map { |status, label| [label, status] }
  end

  # The feeds' category is named once YouTube's are loaded
  def episode_youtube_category_options(episode, config, categories)
    titles = categories.to_h.invert
    feeds = episode.youtube_feeds.map { |feed| feed.youtube_config.category_id.presence }
    unnamed = feeds.any? && titles.empty?
    inherit = unnamed ? [t("episodes.form_youtube.inherit"), ""] : episode_youtube_inherit_option(feeds.map { |id| titles[id] || id })

    [inherit] + youtube_kept_options(categories.dup, [config.category_id_was, config.category_id])
  end

  # A channel's playlists, with the feed's own named
  def episode_youtube_playlist_options(feed, config, playlists)
    binding = feed.youtube_channel_feed_binding
    choices = Array(playlists).map do |playlist|
      [playlist.podcast ? t("feeds.form_youtube_settings.playlists.podcast", title: playlist.title) : playlist.title, playlist.id]
    end
    own = [config.playlist_ids_was.to_h[binding.channel_id], config.playlist_id(binding.channel_id)]

    [episode_youtube_inherit_option([binding.playlist_title.presence || binding.playlist_id.presence])] + youtube_kept_options(choices, own)
  end

  # Those details, there to fill in when the episode has none yet
  def episode_youtube_config(episode)
    episode.youtube_config || episode.build_youtube_config
  end

  # e.g. "00:01:23 - 00:02:00", or "- end" for a section that runs out the file
  def episode_youtube_section(section)
    start, stop = section
    "#{start.to_f.to_time_summary} - #{stop ? stop.to_f.to_time_summary : t("episodes.youtube_statuses.to_the_end")}"
  end

  def episode_integration_label(name, feed)
    "#{name} (#{feed.label})"
  end

  def episode_status_class(episode)
    case episode.publishing_status_was
    when "draft"
      "warning"
    when "scheduled"
      "success text-white"
    else
      "primary text-white"
    end
  end

  def episode_media_status(episode)
    status = episode.media_status
    if status == "invalid"
      "error"
    elsif status == "incomplete" && episode.published_at.present?
      "incomplete-published"
    else
      status
    end
  end

  def episode_border_color(episode)
    case episode.publishing_status
    when "draft"
      "warning"
    when "scheduled"
      "success"
    else
      "primary"
    end
  end

  def episode_publishing_status_options
    PublishingStatus::STATUSES.map { |val| [I18n.t("helpers.label.episode.publishing_statuses.#{val}"), val] }
  end

  def episodes_path_or_podcast_episodes_path(podcast_id = nil)
    if podcast_id.present?
      podcast_episodes_path(podcast_id)
    else
      episodes_path
    end
  end

  def episode_media_duration(media)
    (media.duration || 0).to_time_summary
  end

  def episode_destroy_image_path(episode, form)
    if episode.new_record?
      new_podcast_episode_path episode.podcast_id, uploads_destroy_params(form)
    else
      edit_episode_path episode, uploads_destroy_params(form)
    end
  end

  def episode_retry_image_path(episode, form)
    if episode.new_record?
      new_podcast_episode_path episode.podcast_id, uploads_retry_params(form)
    else
      episode_path episode, uploads_retry_params(form)
    end
  end

  def episode_media_label(episode, media)
    medium = episode.medium || "audio"
    I18n.t("helpers.label.media_resource.original_url.#{medium}", position: media.position)
  end

  def episode_medium_options(episode = nil)
    ordered_keys =
      if episode&.medium_video? || apple_hls_ui_enabled?(episode&.podcast_id) || youtube_ui_enabled?(episode&.podcast_id)
        %w[audio uncut video passthru override]
      else
        %w[audio uncut passthru override]
      end
    ordered_keys.map { |k| [I18n.t("helpers.label.episode.mediums.#{k}"), k] }
  end

  def episode_media_updated_at(episode)
    episode_all_media(episode).maximum(:updated_at)
  end

  def episode_all_media(episode)
    episode.media.append(episode.uncut).compact.reject(&:new_record?)
  end

  def episode_category_button_class(episode, value)
    if episode.categories.include?(value)
      "btn-primary"
    else
      "btn-light"
    end
  end

  def episode_transcript_options
    Transcript.formats.keys.map { |k| [I18n.t("helpers.label.transcript.formats.#{k}"), k] }
  end

  private

  def feed_integration_status(episode, integration, feed)
    integration_episode = feed.integration_episode(episode, integration)
    return "disconnected" unless integration_episode

    status = integration_episode.delivery_status(true)

    if !status
      "disconnected"
    elsif status.new_record?
      "new"
    elsif !status.uploaded?
      "incomplete"
    elsif integration_episode.error_state?
      "error"
    elsif !status.delivered?
      integration_episode.processing_status_label
    else
      "complete"
    end
  end
end
