class EpisodeYoutubeController < ApplicationController
  before_action :set_episode

  # GET /episodes/1/youtube
  def show
    authorize @episode, :show?

    # a thumbnail marked to be deleted shows as that, until it is saved
    @episode.assign_attributes(episode_params)
  end

  # PATCH/PUT /episodes/1/youtube
  def update
    authorize @episode, :update?
    @episode.assign_attributes(episode_params)

    if @episode.save
      @episode.copy_media
      # the pipeline brings the episode's videos in line with what changed
      @podcast.publish! if @episode.youtube_config&.saved_details?
      redirect_to episode_youtube_path(@episode), notice: t(".notice")
    else
      flash.now[:error] = t(".error")
      render :show, status: :unprocessable_entity
    end
  end

  private

  def set_episode
    @episode = Episode.find_by_guid!(params[:episode_id])
    @podcast = @episode.podcast
    user_not_authorized unless helpers.episode_youtube_tab?(@episode)
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end

  def episode_params
    params.fetch(:episode, {}).permit(
      youtube_config_attributes: [:title, :description, :thumbnail_source, *Youtube::EpisodeConfig::DECLARATIONS],
      youtube_thumbnails_attributes: %i[id original_url size _destroy _retry]
    )
  end
end
