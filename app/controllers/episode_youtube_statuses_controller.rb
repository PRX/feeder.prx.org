class EpisodeYoutubeStatusesController < ApplicationController
  before_action :set_episode

  # GET /episodes/1/youtube_status
  def show
    authorize @episode, :show?

    @statuses = helpers.episode_youtube_statuses(@episode)

    render layout: false
  end

  private

  def set_episode
    @episode = Episode.find_by_guid!(params[:episode_id])
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end
end
