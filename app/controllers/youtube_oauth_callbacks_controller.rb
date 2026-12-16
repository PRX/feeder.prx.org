# Where Google sends the user back, after YoutubeCredentialsController#create
class YoutubeOauthCallbacksController < ApplicationController
  def show
    pending = session[:youtube_oauth] || {}

    # a reloaded callback, after its request was already handled
    if same_state?(pending["completed"])
      return redirect_to podcast_integrations_path(pending["podcast_id"])
    end

    @podcast = Podcast.find_by(id: pending["podcast_id"]) if same_state?(pending["state"])
    return redirect_to root_path, alert: t(".invalid_state") unless @podcast

    authorize @podcast, :show?
    authorize Youtube::Credential.new(account_id: @podcast.account_id), :create?
    return user_not_authorized unless Youtube.enabled_for?(@podcast.id)

    # the code only works once, so the request is finished either way
    session[:youtube_oauth] = {"completed" => pending["state"], "podcast_id" => @podcast.id}

    if params[:code].blank?
      redirect_to podcast_integrations_path(@podcast), alert: t(".denied")
    else
      connect_channel
    end
  end

  private

  def connect_channel
    credential = Youtube::Credential.connect!(
      account_id: @podcast.account_id,
      code: params[:code],
      redirect_uri: youtube_oauth_callback_url,
      user_id: current_user.user_id
    )
    redirect_to podcast_integrations_path(@podcast), notice: t(".notice", channel: credential.channel_title)
  rescue Youtube::Credential::ConnectError => error
    Rails.logger.error("Unable to connect YouTube channel", podcast_id: @podcast.id, reason: error.reason, error: error.message)
    redirect_to podcast_integrations_path(@podcast), alert: t(".errors.#{error.reason}")
  end

  def same_state?(expected)
    expected.present? && ActiveSupport::SecurityUtils.secure_compare(expected, params[:state].to_s)
  end
end
