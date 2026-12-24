class FeedYoutubeConnectionsController < ApplicationController
  SELECTIONS = %i[credential_id playlist_id category_id].freeze

  def show
    @podcast = Podcast.find(params[:podcast_id])
    @feed = @podcast.feeds.find(params[:feed_id])
    authorize @feed, :show?
    return head(:not_found) unless @feed.youtube_connectable? && @feed.youtube_enabled?

    # Keep the form's unsaved selections while the options load.
    @youtube_settings = Youtube::FeedSettings.new(@feed, params.permit(*SELECTIONS))
    params.permit(errors: {playlist_id: [], category_id: []}).fetch(:errors, {}).each do |field, messages|
      messages.each { |message| @youtube_settings.errors.add(field, message) }
    end
    load_options(policy_scope(Youtube::Credential).for_account(@podcast.account_id).find_by(id: @youtube_settings.credential_id))
  rescue ActiveRecord::RecordNotFound => error
    render_not_found(error)
  end

  private

  def load_options(credential)
    @playlists = []
    @categories = []
    return unless credential

    @playlists = credential.playlists
    @categories = credential.video_categories
  rescue Youtube::ApiError, Youtube::Oauth::Error, Youtube::Credential::RevokedError => error
    Rails.logger.error("Unable to load YouTube channel options", feed_id: @feed.id, youtube_credential_id: credential.id, error: error.message)
    @lookup_failed = true
  end
end
