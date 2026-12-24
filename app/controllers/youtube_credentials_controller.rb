class YoutubeCredentialsController < ApplicationController
  before_action :set_podcast
  before_action :set_credential, only: :destroy

  # Starts Google's consent flow, which ends in YoutubeOauthCallbacksController
  def create
    authorize Youtube::Credential.new(account_id: @podcast.account_id), :create?

    state = SecureRandom.urlsafe_base64(32)
    session[:youtube_oauth] = {"state" => state, "podcast_id" => @podcast.id}

    url = Youtube::Oauth.authorization_url(state: state, redirect_uri: youtube_oauth_callback_url)
    redirect_to url, allow_other_host: true
  end

  def destroy
    authorize @credential, :destroy?

    if @credential.destroy
      redirect_to podcast_integrations_path(@podcast), notice: t(".notice")
    else
      alert = @credential.errors.full_messages.to_sentence.presence || t(".error")
      redirect_to podcast_integrations_path(@podcast), alert: alert
    end
  end

  private

  def set_podcast
    @podcast = Podcast.find(params[:podcast_id])
    authorize @podcast, :show?
    user_not_authorized unless Youtube.enabled_for?(@podcast.id)
  rescue ActiveRecord::RecordNotFound => error
    render_not_found(error)
  end

  def set_credential
    @credential = policy_scope(Youtube::Credential)
      .for_account(@podcast.account_id)
      .find(params[:id])
  rescue ActiveRecord::RecordNotFound => error
    render_not_found(error)
  end
end
