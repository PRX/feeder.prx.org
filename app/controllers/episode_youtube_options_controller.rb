class EpisodeYoutubeOptionsController < ApplicationController
  before_action :set_episode

  # GET /episodes/1/youtube_options
  def show
    authorize @episode, :show?
    return head(:not_found) unless helpers.episode_youtube_card?(@episode)

    # Keep the form's unsaved selections while the options load.
    @config = helpers.episode_youtube_config(@episode)
    @config.assign_attributes(params.permit(:category_id, playlist_ids: {}))
    load_options

    render layout: false
  end

  private

  def set_episode
    @episode = Episode.find_by_guid!(params[:episode_id])
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end

  # Each channel's playlists, and the categories every channel has
  def load_options
    @playlists = {}
    @categories = []

    credentials = policy_scope(Youtube::Credential).for_account(@episode.podcast.account_id)
    @episode.youtube_feeds.each do |feed|
      binding = feed.youtube_channel_feed_binding
      next unless (credential = credentials.find_by(id: binding.credential_id))

      @playlists[binding.channel_id] = credential.playlists
      @categories = credential.video_categories if @categories.empty?
    end
  rescue Youtube::ApiError, Youtube::Oauth::Error, Youtube::Credential::RevokedError => error
    Rails.logger.error("Unable to load YouTube channel options", episode_id: @episode.id, error: error.message)
    @lookup_failed = true
  end
end
