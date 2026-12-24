class PodcastsController < ApplicationController
  include Prx::Api
  include SlackHelper

  before_action :set_podcast, only: %i[show edit update destroy]

  # GET /podcasts
  def index
    @podcasts =
      policy_scope(Podcast)
        .filter_by_title(params[:q])
        .sort_by_alias(params[:sort])
        .paginate(params[:page], params[:per])
  end

  # GET /podcasts/1
  def show
    authorize @podcast

    @recently_published_episodes = @podcast.episodes.published.dropdate_desc.limit(4)
    @episode_count = @podcast.episodes.published.length
    @next_scheduled_episodes = @podcast.episodes.draft_or_scheduled.dropdate_asc.limit(4)

    @feeds = @podcast.feeds.tab_order
  end

  # GET /podcasts/new
  def new
    @podcast = Podcast.new(podcast_params)

    # TODO: get the default account from ID somehow
    @podcast.prx_account_uri = helpers.podcast_account_name_options(@podcast).first.last
    @podcast.clear_attribute_changes(%i[prx_account_uri])
  end

  # GET /podcasts/1/edit
  def edit
    @podcast.assign_attributes(podcast_params)
    authorize @podcast, :show?
  end

  # POST /podcasts
  def create
    @podcast = Podcast.new(podcast_params)
    authorize @podcast

    respond_to do |format|
      if @podcast.save
        @podcast.copy_media
        @podcast.publish!
        send_slack(compose_message(@podcast))
        format.html { redirect_to podcast_url(@podcast), notice: t(".notice") }
      else
        flash.now[:error] = t(".error")
        format.html { render :new, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /podcasts/1
  def update
    @podcast.assign_attributes(podcast_params)
    authorize @podcast

    respond_to do |format|
      if @podcast.save
        @podcast.copy_media
        @podcast.publish!
        format.html { redirect_to edit_podcast_url(@podcast), notice: t(".notice") }
      else
        flash.now[:error] = t(".error")
        format.html { render :edit, status: :unprocessable_entity }
      end
    end
  rescue ActiveRecord::StaleObjectError
    render :edit, status: :conflict
  end

  # DELETE /podcasts/1
  def destroy
    authorize @podcast

    respond_to do |format|
      if @podcast.destroy
        format.html { redirect_to podcasts_url, notice: t(".notice") }
      else
        format.html do
          flash.now[:error] = t(".error")
          render :edit, status: :unprocessable_entity
        end
      end
    end
  end

  private

  def set_podcast
    @podcast = Podcast.find(params[:id])
    @podcast.locking_enabled = true
  rescue ActiveRecord::RecordNotFound => e
    render_not_found(e)
  end

  def podcast_params
    nilify params.fetch(:podcast, {}).permit(
      :lock_version,
      :title,
      :prx_account_uri,
      :link,
      :explicit,
      *Podcast::DECLARATIONS,
      :serial_order,
      :language,
      :owner_name,
      :owner_email,
      :author_name,
      :author_email,
      :managing_editor_name,
      :managing_editor_email,
      :copyright,
      :complete,
      categories: [],
      default_feed_attributes: [
        :id,
        :subtitle,
        :description,
        itunes_category: [],
        itunes_subcategory: [],
        feed_images_attributes: %i[id original_url size alt_text caption credit _destroy _retry],
        itunes_images_attributes: %i[id original_url size alt_text caption credit _destroy _retry]
      ],
      persons_attributes: [
        :id, :name, :role, :organization, :href, :_destroy
      ],
      locations_attributes: [
        :id, :name, :rel, :latitude, :longitude, :osm, :country, :_destroy
      ]
    )
  end

  def compose_message(podcast)
    title = "<#{podcast_url(podcast.id)}|#{sub_escapes(podcast.title)}>"
    intro = "A new podcast has been created: #{title}"
    id = "ID: #{podcast.id}"
    planner = "<#{podcast_planner_url(podcast.id)}|Schedule episodes>"
    imports = "<#{podcast_imports_url(podcast.id)}|Start a new import>"
    [intro, id, planner, imports].join("\n")
  end

  def sub_escapes(text)
    text.gsub(/[&<>]/, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;")
  end
end
