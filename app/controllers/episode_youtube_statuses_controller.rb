class EpisodeYoutubeStatusesController < ApplicationController
  before_action :set_episode

  # GET /episodes/1/youtube_status
  def show
    authorize @episode, :show?

    @youtube_episodes = helpers.episode_youtube_episodes(@episode)

    render layout: false
  end

  # PUT /episodes/1/youtube_status?feed_id=2
  def update
    authorize @episode, :update?

    youtube_episode = helpers.episode_youtube_episodes(@episode).find { |found| found.feed.id == params[:feed_id].to_i }

    if youtube_episode&.replaceable? && Youtube::Publisher.new(youtube_episode.feed).replace!(youtube_episode)
      # the pipeline follows the new upload through
      @episode.podcast.publish!
      redirect_to edit_episode_path(@episode), notice: t(".notice"), status: :see_other
    else
      redirect_to edit_episode_path(@episode), alert: t(".alert"), status: :see_other
    end
  end

  private

  def set_episode
    @episode = Episode.find_by_guid!(params[:episode_id])
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end
end
