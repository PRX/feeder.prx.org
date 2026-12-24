module PodcastIntegrationsPage
  extend ActiveSupport::Concern

  private

  def load_integrations_page(new_apple_key: nil)
    load_apple_credentials(new_apple_key: new_apple_key)
    load_youtube_credentials
  end

  def load_apple_credentials(new_apple_key: nil)
    @apple_keys = policy_scope(Apple::Key)
      .for_account(@podcast.account_id)
      .includes(:podcasts)
      .order(:created_at)
    @new_apple_key = new_apple_key || Apple::Key.new(account_id: @podcast.account_id)
    @connected_apple_show_ids = @podcast.feeds
      .joins(:apple_show_feed_binding)
      .distinct
      .pluck("apple_show_feed_bindings.apple_show_id")
  end

  def load_youtube_credentials
    @youtube_credentials = policy_scope(Youtube::Credential)
      .for_account(@podcast.account_id)
      .order(:created_at)
  end
end
