class EpisodesController < ApplicationController
  include EmbedPlayerHelper

  before_action :set_episode, only: %i[show overview edit update destroy]
  before_action :set_podcast

  # GET /episodes
  def index
    if params[:sort].present?
      @episodes =
        episodes_query
          .paginate(params[:page], params[:per])
    else
      @published_episodes =
        episodes_query
          .published
          .dropdate_desc
          .paginate(params[:published_page], params[:per])
      @scheduled_episodes =
        episodes_query
          .draft_or_scheduled
          .dropdate_asc
          .paginate(params[:scheduled_page], params[:per])
    end
  end

  # GET /episodes/export
  def export
    data = CSV.generate(headers: true) do |csv|
      csv << %w[item_guid title published_at enclosure_url player_url player_iframe].map { |k| t(".#{k}") }

      episodes_query.reorder("").dropdate_desc.includes(:contents, :uncut, podcast: :default_feed).each do |e|
        encl = e.enclosure_url if e.enclosure_ready?
        ep_url = embed_player_episode_url(e)
        iframe = embed_player_episode_iframe(e)
        csv << [e.item_guid, e.title, e.published_at || e.released_at, encl, ep_url, iframe]
      end
    end

    send_data data, filename: t(".filename", podcast: @podcast.title.parameterize.underscore)
  end

  # GET /episodes/1
  def show
    authorize @episode
    if @episode.published? || @episode.first_rss_published_at?
      redirect_to episode_overview_path(@episode.guid)
    else
      redirect_to edit_episode_url(@episode)
    end
  end

  # GET /episodes/new
  def new
    @episode = @podcast.episodes.new(episode_params)
    @episode.clear_attribute_changes(%i[podcast_id])
    @episode.strict_validations = true
    @episode.valid? if turbo_frame_request?
    authorize @episode, :create?
  end

  # GET /episodes/1/overview
  def overview
    authorize @episode, :show?
  end

  # GET /episodes/1/edit
  # /episodes/ec20a58f-02e0-409e-8b4c-7bd89e52f7f7/edit
  def edit
    @episode.assign_attributes(episode_params)
    authorize @episode, :show?
    @episode.valid?
  end

  # POST /podcasts/1/episodes
  def create
    @episode = @podcast.episodes.new(episode_params)
    @episode.strict_validations = true
    authorize @episode

    respond_to do |format|
      if @episode.save
        @episode.copy_media
        @episode.publish!
        format.html { redirect_to edit_episode_url(@episode), notice: t(".notice") }
      elsif @episode.errors.added?(:base, :media_not_ready)
        flash.now[:error] = t(".media_not_ready")
        format.html { render :edit, status: :unprocessable_entity }
      else
        flash.now[:error] = t(".error")
        format.html { render :new, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /episodes/1
  def update
    @episode.assign_attributes(episode_params)
    authorize @episode

    respond_to do |format|
      if @episode.save
        @episode.copy_media
        @episode.publish!
        format.html { redirect_to edit_episode_url(@episode), notice: t(".notice") }
      elsif @episode.errors.added?(:base, :media_not_ready)
        flash.now[:error] = t(".media_not_ready")
        format.html { render :edit, status: :unprocessable_entity }
      else
        flash.now[:error] = t(".error")
        format.html { render :edit, status: :unprocessable_entity }
      end
    end
  rescue ActiveRecord::StaleObjectError
    render :edit, status: :conflict
  end

  # DELETE /episodes/1
  def destroy
    authorize @episode

    respond_to do |format|
      if @episode.destroy
        @episode.publish!
        format.html { redirect_to podcast_episodes_url(@episode.podcast_id), notice: t(".notice") }
      else
        format.html do
          flash.now[:error] = t(".error")
          render :show, status: :unprocessable_entity
        end
      end
    end
  end

  private

  def set_episode
    @episode = if params[:id]
      Episode.find_by_guid!(params[:id])
    elsif params[:episode_id]
      Episode.find_by_guid!(params[:episode_id])
    end
    @episode.strict_validations = true
    @episode.locking_enabled = true
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end

  def set_podcast
    if @episode
      @podcast = @episode.podcast
    elsif params[:podcast_id].present?
      @podcast = Podcast.find(params[:podcast_id])
      authorize @podcast, :show?
    end
  end

  def episodes_base
    if @podcast
      policy_scope(@podcast.episodes).reorder(nil)
    else
      policy_scope(Episode).all
    end
  end

  def episodes_query
    episodes_base
      .filter_by_title(params[:q])
      .filter_by_alias(params[:filter])
      .sort_by_alias(params[:sort])
  end

  def episode_params
    nilify(params.fetch(:episode, {}).permit(
      :lock_version,
      :title,
      :clean_title,
      :subtitle,
      :description,
      :production_notes,
      :explicit_option,
      *Podcast::DECLARATIONS,
      :itunes_type,
      :season_number,
      :episode_number,
      :author_name,
      :author_email,
      :released_at,
      :publishing_status,
      :url,
      :item_guid,
      :original_guid,
      categories: [],
      feed_ids: [],
      images_attributes: %i[id original_url size alt_text caption credit _destroy _retry],
      persons_attributes: %i[id name role organization href _destroy],
      locations_attributes: %i[id name rel latitude longitude osm country _destroy],
      **preview_image_params,
      **youtube_params
    ).tap do |p|
      p[:released_at] = released_at_zone.parse(p[:released_at]) if p[:released_at].present?
    end)
  end

  # only an episode with a video has an image to preview it
  def preview_image_params
    return {} unless @episode&.video_media?

    {preview_images_attributes: %i[id original_url size _destroy _retry]}
  end

  # only an episode with a video to publish has details of its own for YouTube
  def youtube_params
    return {} unless @episode && helpers.episode_youtube_settings?(@episode)

    {youtube_config_attributes: [:description, :offered_description, :privacy_status, :category_id, {playlist_ids: {}}]}
  end

  # released_at needs to be parsed in the selected zone
  def released_at_zone
    zone_name = params.fetch(:episode, {}).fetch(:released_at_zone, "")
    ActiveSupport::TimeZone[zone_name] || ActiveSupport::TimeZone["UTC"]
  end
end
