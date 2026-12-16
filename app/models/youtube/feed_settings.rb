# frozen_string_literal: true

module Youtube
  # A feed's YouTube settings as edited on the feed form, shaped like the
  # records they save:
  #
  # - credential_id: the channel this feed publishes to (its
  #   ChannelFeedBinding); blank for none
  # - playlist_id: a playlist of that channel to add videos to; blank for none
  # - everything else: the options on its Config
  #
  # Every attribute is optional. A missing one keeps the saved setting, so a
  # form that doesn't render a field can't clear it.
  #
  # The feed saves them with its own changes:
  #
  #   feed.update(youtube_settings: {credential_id: "12", publish_enabled: "1"})
  class FeedSettings
    include ActiveModel::Model

    BINDING_ATTRIBUTES = %i[credential_id playlist_id].freeze
    CONFIG_ATTRIBUTES = %i[
      publish_enabled privacy_status on_unpublish on_media_change category_id
      made_for_kids notify_subscribers contains_synthetic_media paid_product_placement
    ].freeze
    ATTRIBUTES = (BINDING_ATTRIBUTES + CONFIG_ATTRIBUTES).freeze
    BOOLEANS = %i[publish_enabled made_for_kids notify_subscribers contains_synthetic_media paid_product_placement].freeze

    attr_reader :feed

    validate :youtube_must_be_enabled
    validate :credential_must_be_available
    validate :playlist_must_be_readable
    validate :records_must_be_valid

    def initialize(feed, attributes = {})
      @feed = feed
      @submitted = attributes.to_h.symbolize_keys.slice(*ATTRIBUTES)
    end

    # Field errors look for aliases on their model (bootstrap_field_errors.rb).
    def attribute_aliases
      {}
    end

    def error_message_aliases
      {}
    end

    ATTRIBUTES.each do |name|
      define_method(name) { submitted?(name) ? cast(name, @submitted[name]) : public_send(:"#{name}_was") }
      define_method(:"#{name}_changed?") { submitted?(name) && public_send(name) != public_send(:"#{name}_was") }
    end

    # Read from the database, since applying the settings changes the records
    # in memory, and a failed save re-renders the form with them.
    BINDING_ATTRIBUTES.each do |name|
      define_method(:"#{name}_was") { binding&.attribute_in_database(name).to_s }
    end

    CONFIG_ATTRIBUTES.each do |name|
      define_method(:"#{name}_was") do
        value = config&.persisted? ? config.attribute_in_database(name) : Youtube::Config.column_defaults[name.to_s]
        BOOLEANS.include?(name) ? !!value : value.to_s
      end
    end

    def playlist_title_was
      binding&.attribute_in_database(:playlist_title)
    end

    # A new feed can't connect, since its binding needs a saved feed.
    def connectable?
      feed.youtube_connectable? && feed.persisted?
    end

    def connected?
      credential_id.present?
    end

    # The account's channels, including any that need reconnecting.
    def credentials
      @credentials ||= Youtube::Credential.for_account(feed.podcast&.account_id).order(:created_at).to_a
    end

    def credential
      credentials.find { |credential| credential.id.to_s == credential_id } if connected?
    end

    def binding
      feed.youtube_channel_feed_binding
    end

    def config
      feed.youtube_config
    end

    # Change the feed's binding and config to the submitted settings before
    # the feed validates. They save with the feed.
    def apply
      return if @applied

      @applied = true
      return unless @submitted.any? && connectable? && feed.youtube_enabled?

      new_channel = channel_changed?
      apply_binding
      apply_config(new_channel)
    end

    private

    def submitted?(name)
      @submitted.key?(name)
    end

    def cast(name, value)
      BOOLEANS.include?(name) ? !!ActiveModel::Type::Boolean.new.cast(value) : value.to_s
    end

    def channel_changed?
      credential.present? && credential.channel_id != binding&.channel_id_in_database
    end

    def apply_binding
      if !connected?
        binding&.mark_for_destruction
      elsif credential
        record = binding || feed.build_youtube_channel_feed_binding
        record.credential = credential unless record.credential_id == credential.id
        apply_playlist(record)
      end
    end

    # A playlist belongs to its channel, so the saved one is dropped when
    # the channel changes.
    def apply_playlist(record)
      if playlist_id.blank? || (record.credential_id_changed? && !playlist_id_changed?)
        record.assign_attributes(playlist_id: nil, playlist_title: nil)
      elsif playlist_id_changed?
        playlist = find_playlist
        record.assign_attributes(playlist_id: playlist.id, playlist_title: playlist.title) if playlist
      end
    end

    # Read the playlist from YouTube, to check the channel owns it.
    def find_playlist
      playlist = credential.api.playlist(playlist_id)
      return playlist if playlist&.channel_id == credential.channel_id

      @playlist_error = :not_found
      nil
    rescue Youtube::ApiError, Youtube::Oauth::Error, Youtube::Credential::RevokedError => error
      Rails.logger.error("Unable to read YouTube playlist", feed_id: feed.id, playlist_id: playlist_id, error: error.message)
      @playlist_error = :lookup_failed
      nil
    end

    # The options outlast a disconnected channel, with publishing turned off.
    def apply_config(new_channel)
      return if config.nil? && !credential

      record = config || feed.build_youtube_config
      CONFIG_ATTRIBUTES.each do |name|
        next unless submitted?(name)

        value = public_send(name)
        record[name] = BOOLEANS.include?(name) ? value : value.presence
      end
      record.publish_enabled = false unless credential
      record.reset_publish_after if new_channel && record.publish_enabled?
    end

    def youtube_must_be_enabled
      errors.add(:base, :not_enabled) if @submitted.any? && !feed.youtube_enabled?
    end

    def credential_must_be_available
      errors.add(:credential_id, :unavailable) if connectable? && connected? && credential.nil?
    end

    def playlist_must_be_readable
      errors.add(:playlist_id, @playlist_error) if @playlist_error
    end

    # Report the records' own errors on the fields that set them.
    def records_must_be_valid
      copy_errors(binding, credential: :credential_id, channel_id: :credential_id)
      copy_errors(config)
    end

    def copy_errors(record, fields = {})
      return if record.nil? || record.marked_for_destruction? || !record.changed_for_autosave? || record.valid?

      record.errors.each do |error|
        field = fields.fetch(error.attribute, error.attribute)
        errors.add(ATTRIBUTES.include?(field) ? field : :base, error.message)
      end
    end
  end
end
