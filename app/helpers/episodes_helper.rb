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
  def episode_youtube_episodes(episode)
    youtube_ui_enabled?(episode&.podcast_id) ? episode.youtube_episodes : []
  end

  # As for any integration, from the episode's delivery status, except
  # where that would mislead and YouTube has a status of its own
  def episode_youtube_status(youtube_episode)
    if !youtube_episode.connected?
      "disconnected"
    elsif youtube_episode.not_publishable?
      "not_publishable"
    elsif youtube_episode.missing?
      "missing"
    elsif youtube_episode.archived? || youtube_episode.private_on_youtube?
      "archived"
    elsif youtube_episode.outdated? && !youtube_episode.error_state?
      "outdated"
    else
      feed_integration_status(youtube_episode.feeder_episode, :youtube, youtube_episode.feed)
    end
  end

  # What a status of YouTube's own means, for the help beside it
  def episode_youtube_status_hint(youtube_episode, status)
    hint = (status == "archived" && youtube_episode.private_on_youtube?) ? "private_on_youtube" : status
    key = "episodes.youtube_statuses.hints.#{hint}"
    t(key) if I18n.exists?(key)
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
