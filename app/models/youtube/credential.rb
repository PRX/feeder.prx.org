# frozen_string_literal: true

module Youtube
  # A Google account's grant to manage one YouTube channel, owned by a PRX
  # account and available to every podcast in it.
  class Credential < ApplicationRecord
    # Refresh ahead of Google's expiry, so a token is never used at its edge
    EXPIRY_MARGIN = 5.minutes

    # The grant no longer works, and the channel must be connected again
    class RevokedError < StandardError; end

    # Connecting failed, for a reason the user can be told about
    class ConnectError < StandardError
      attr_reader :reason

      def initialize(reason, message = nil)
        @reason = reason
        super(message || reason.to_s)
      end
    end

    has_many :channel_feed_bindings, class_name: "Youtube::ChannelFeedBinding", inverse_of: :credential
    has_many :videos, class_name: "Youtube::Video", inverse_of: :credential, dependent: :nullify

    enum :status, {active: 0, revoked: 1}

    encrypts :refresh_token
    encrypts :access_token

    validates :account_id, presence: true
    validates :channel_id, presence: true, uniqueness: {scope: :account_id}

    before_destroy :protect_connected_credential, :revoke_grant
    before_destroy :forget_video_snapshots, prepend: true

    scope :for_account, ->(account_id) { where(account_id: account_id) }

    # Finish Google's consent flow: trade the code for tokens, then save them
    # for the channel they belong to. Connecting a channel again replaces its
    # tokens.
    def self.connect!(account_id:, code:, redirect_uri:, user_id: nil)
      tokens = Oauth.exchange_code(code, redirect_uri: redirect_uri)
      unless tokens.refresh_token.present? && tokens.scope?(Oauth::SCOPE)
        discard_grant(tokens)
        raise ConnectError.new(:missing_scope)
      end

      channel = lookup_channel(tokens)

      find_or_initialize_by(account_id: account_id, channel_id: channel.id).tap do |credential|
        credential.update!(
          channel_title: channel.title,
          long_uploads_status: channel.long_uploads_status,
          refresh_token: tokens.refresh_token,
          access_token: tokens.access_token,
          access_token_expires_at: tokens.expires_at,
          scopes: tokens.scopes,
          status: :active,
          connected_by_user_id: user_id
        )
      end
    rescue Oauth::Error => err
      raise ConnectError.new(:exchange_failed, err.message)
    end

    def self.lookup_channel(tokens)
      channel = Api.new(access_token: tokens.access_token).my_channels.first
      return channel if channel

      discard_grant(tokens)
      raise ConnectError.new(:no_channel)
    rescue ApiError => err
      discard_grant(tokens)
      raise ConnectError.new(:channel_lookup_failed, err.message)
    end

    # A grant feeder won't keep is revoked, not left behind at Google
    def self.discard_grant(tokens)
      Oauth.revoke(tokens.refresh_token.presence || tokens.access_token)
    rescue Oauth::Error => err
      Rails.logger.error("Unable to revoke unused YouTube grant", error: err.message)
    end

    private_class_method :lookup_channel, :discard_grant

    def api
      Api.new(access_token: fresh_access_token)
    end

    # An access token with time left on it, refreshed when needed
    def fresh_access_token
      raise RevokedError, "YouTube channel #{channel_id} must be reconnected" if revoked?

      if access_token.present? && access_token_expires_at&.after?(EXPIRY_MARGIN.from_now)
        access_token
      else
        refresh_access_token!
      end
    end

    def refresh_access_token!
      tokens = Oauth.refresh(refresh_token)
      update!(
        access_token: tokens.access_token,
        access_token_expires_at: tokens.expires_at,
        scopes: tokens.scopes.presence || scopes
      )
      access_token
    rescue Oauth::Error => err
      raise unless err.invalid_grant?

      mark_revoked!
      raise RevokedError, "YouTube channel #{channel_id} must be reconnected"
    end

    # Have the next call refresh the token, after YouTube turned it down
    def expire_access_token!
      update!(access_token_expires_at: nil)
    end

    # The tokens are useless once Google stops honoring the grant
    def mark_revoked!
      update!(status: :revoked, refresh_token: nil, access_token: nil, access_token_expires_at: nil)
    end

    # YouTube only allows videos over 15 minutes from verified channels
    def long_uploads?
      long_uploads_status == "allowed"
    end

    # Read the channel's title and upload limits again
    def refresh_channel!
      channel = api.my_channels.find { |found| found.id == channel_id }
      update!(channel_title: channel.title, long_uploads_status: channel.long_uploads_status) if channel
    end

    def channel_url
      "https://www.youtube.com/channel/#{channel_id}"
    end

    # The feeds publishing to the channel
    def connected_feeds
      Feed.where(id: channel_feed_bindings.select(:feed_id))
    end

    def in_use?
      channel_feed_bindings.exists?
    end

    def playlists
      api.my_playlists
    end

    # Categories are the same for every channel, so one lookup serves them all
    def video_categories
      Rails.cache.fetch("youtube/video_categories", expires_in: 1.day) do
        api.video_categories.map { |category| [category.title, category.id] }
      end
    end

    private

    # Disconnect its feeds first, so none is left publishing to nothing
    def protect_connected_credential
      return unless in_use?

      errors.add(:base, :in_use)
      throw :abort
    end

    # What YouTube returned about the channel's videos goes with the grant
    def forget_video_snapshots
      Youtube::SyncLog.episodes
        .where(external_show_id: channel_id, feeder_id: videos.select(:episode_id))
        .update_all(api_response: nil)
    end

    # YouTube's developer policies require revoking the grant on disconnect
    def revoke_grant
      token = refresh_token.presence || access_token.presence
      Oauth.revoke(token) if token
    rescue Oauth::Error => err
      Rails.logger.error("Unable to revoke YouTube grant", youtube_credential_id: id, error: err.message)
      errors.add(:base, :revoke_failed)
      throw :abort
    end
  end
end
