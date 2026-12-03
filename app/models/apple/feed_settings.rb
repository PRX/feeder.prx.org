# frozen_string_literal: true

module Apple
  # A feed's Apple settings as edited on the feed form, shaped like the
  # records they save:
  #
  # - connection: this feed's Apple show (its ShowFeedBinding); blank for none
  # - delivery: where its delegated delivery config points; blank for no
  #   config, OWN for this feed's own binding (which may not exist until
  #   this save connects it), or the id of a public feed's binding
  # - publish_enabled, sync_blocks_rss: the delivery config's flags
  # - hls_enabled: whether a public feed's binding delivers HLS video
  #
  # Every attribute is optional. A missing one keeps the saved setting, so
  # a form that doesn't render a field can't clear it.
  #
  # The feed saves them with its own changes:
  #
  #   feed.update(apple_settings: {connection: "6813172774", delivery: "own"})
  #
  #   This class models Feed rails form semantics! The data in this class comes from the following templates:
  #  ┌───────────────────────────────────────────┬─────────────────────────────────────────────────────────────────────────────────────────────┬────────────────────────────────────────────┐
  #  │                 Template                  │                                            Role                                             │             Fields it submits              │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feeds/_form.html.erb                      │ The feed form; renders the Apple section when the feed is connectable                   │ none itself                                │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feeds/_form_apple_settings.html.erb       │ The Apple section; opens fields_for :apple_settings and shows HLS errors                    │ none itself                                │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feeds/_apple_settings_delivery.html.erb   │ Delivery choice and its flags                                                               │ delivery, publish_enabled, sync_blocks_rss │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feeds/_apple_settings_connection.html.erb │ Lazy turbo frame for the show selector, plus the HLS checkbox                               │ hls_enabled                                │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feeds/_apple_connection_field.html.erb    │ The show selector itself                                                                    │ connection (a select, or a hidden field)   │
  #  ├───────────────────────────────────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┼────────────────────────────────────────────┤
  #  │ feed_apple_connections/show.html.erb      │ Turbo frame response that re-renders the show selector once the shows are loaded from Apple │ connection, via the partial above          │
  #  └───────────────────────────────────────────┴─────────────────────────────────────────────────────────────────────────────────────────────┴────────────────────────────────────────────┘
  class FeedSettings
    include ActiveModel::Model

    OWN = "own"
    MAPPED = "mapped"
    ATTRIBUTES = %i[delivery connection publish_enabled sync_blocks_rss hls_enabled].freeze
    BOOLEANS = %i[publish_enabled sync_blocks_rss hls_enabled].freeze

    attr_reader :feed

    validate :delivery_requirements, if: :delivery_submitted?

    # A new feed can't connect, since saving its binding would save the feed
    # again from inside the feed's own save.
    def initialize(feed, attributes = {})
      @feed = feed
      @submitted = attributes.to_h.symbolize_keys.slice(*ATTRIBUTES)
      @submitted.delete(:connection) if feed.new_record?
    end

    # Field errors look for aliases on their model (bootstrap_field_errors.rb).
    def attribute_aliases
      {}
    end

    def error_message_aliases
      {"delivery_route" => "delivery"}
    end

    ATTRIBUTES.each do |name|
      define_method(name) { submitted?(name) ? cast(name, @submitted[name]) : public_send(:"#{name}_was") }
      define_method(:"#{name}_changed?") { submitted?(name) && public_send(name) != public_send(:"#{name}_was") }
    end

    def connection_was
      @connection_was ||= binding&.apple_show_id.to_s
    end

    # Read from the database, since applying a delivery repoints the config
    # in memory, and a failed save re-renders the form with it.
    def delivery_was
      if saved_binding_id.nil?
        (binding && feed.private?) ? OWN : ""
      elsif binding && saved_binding_id == binding.id
        OWN
      else
        saved_binding_id.to_s
      end
    end

    def publish_enabled_was
      !!config&.publish_enabled?
    end

    def sync_blocks_rss_was
      !!config&.sync_blocks_rss?
    end

    def hls_enabled_was
      !!hls_config&.enabled?
    end

    def connectable?
      feed.apple_connectable?
    end

    def deliverable?
      connectable? && !feed.default?
    end

    # HLS video is delivered through a public feed's own binding.
    def hls_available?
      connectable? && feed.public?
    end

    def own_available?
      feed.persisted?
    end

    def delivering?
      delivery.present?
    end

    def own_show?
      delivery == OWN
    end

    # The form splits :delivery into two selects (route + public feed) that
    # submit the same param. FeederFormBuilder reads these methods for selected
    # values, data-value-was, and .is-changed.
    def delivery_route
      return OWN if own_show?
      return MAPPED if mapped_binding

      ""
    end

    def delivery_route_was
      case delivery_was
      when "", OWN then delivery_was
      else MAPPED
      end
    end

    def delivery_route_changed?
      submitted?(:delivery) && delivery_route != delivery_route_was
    end

    def mapped_delivery
      mapped_binding&.id.to_s
    end

    def mapped_delivery_was
      (delivery_route_was == MAPPED) ? delivery_was : ""
    end

    def mapped_delivery_changed?
      submitted?(:delivery) && mapped_delivery.present? && mapped_delivery != mapped_delivery_was
    end

    # Whether this delivery clears the feed's connection to its Apple show,
    # so saving disconnects it and the form hides the connection fields. Only
    # feeds with a delivery choice (not the default or Megaphone feeds) whose
    # delivery isn't their own show qualify:
    # - A private feed's is cleared, since no other feed can use its show.
    # - A public feed's is cleared when it delivers through another feed's
    #   show or its delivery changes to none. One that already had no
    #   delivery keeps it, since other feeds may deliver through its show.
    #   While they do, a delivery that clears it fails to save.
    def disconnects?
      deliverable? && !own_show? && (feed.private? || delivery.present? || delivery_changed?)
    end

    # Leaving a private feed's own show removes its connection on save.
    def confirm_leaving_own_show?
      delivery_was == OWN && feed.private? && binding.present?
    end

    # The mappable binding a delivery id names. Any other id, such as another
    # podcast's binding, a private feed's, or one another feed delivers
    # through, finds nothing, so validation reports it on the delivery.
    def mapped_binding
      mappable_bindings.find { |binding| binding.id == mapped_binding_id } if mapped_binding_id
    end

    # Other feeds' bindings this feed can map to. The saved mapping stays
    # selectable so a save doesn't clear it when its feed is no longer
    # available.
    def mappable_bindings
      @mappable_bindings ||= Apple::ShowFeedBinding.available_for_delivery(feed).to_a |
        [saved_mapped_binding].compact
    end

    def binding
      feed.apple_show_feed_binding
    end

    def config
      feed.delegated_delivery_config
    end

    def hls_config
      binding&.hls_config
    end

    # Point the feed's config at the submitted delivery before the feed
    # validates. The config saves with the feed.
    def apply
      return if @applied

      @applied = true
      apply_delivery
    end

    # Connect before the feed saves so its config can select a new binding.
    # The feed calls this inside its save transaction, after validation and
    # before any write, so an invalid feed never reads the show from Apple
    # and a failed read leaves nothing to roll back.
    def connect
      return true unless connection_change == :connect

      @connected = connection_changed(connection_binding.connect_existing(connection))
    rescue ActiveRecord::RecordInvalid => error
      error.record.errors.full_messages.each { |message| errors.add(:connection, message) }
      false
    end

    # Disconnect after the feed saves so its config no longer selects the
    # binding.
    def disconnect
      return true unless connection_change == :disconnect

      @disconnected = connection_changed(binding.disconnect)
    end

    # The feed calls this method after connect and disconnect.
    # If this save disconnected a show, it also removed the HLS config of
    # that show.
    # If this save connected a show, do the eligibility check again.
    def save_hls_config
      return true unless hls_submitted?

      # The feed has no Apple show connection.
      if binding.nil?
        # If this save removed the connection, it also removed the
        # Apple::ShowFeedBinding. The Apple::HlsConfig belongs to that
        # binding. Thus, the save also removed the HLS config.
        # In this condition, hls_enabled has no effect.
        #
        # Return true, because there is no error.
        return true if !hls_enabled || @disconnected

        errors.add(:hls_enabled, :requires_connection)
        return false
      end

      # The feed has an Apple show connection.

      # Get the HLS config of the binding. If there is no HLS config, make a
      # new one. The new HLS config is not saved at this time.
      hls = binding.hls_config || binding.build_hls_config

      # A new HLS config with hls_enabled set to false has no data to save.
      # Return true, because there is no error.
      return true if hls.new_record? && !hls_enabled

      # An eligibility check is necessary when hls_enabled is true and one of
      # these conditions occurs:
      # - This save changes hls_enabled from false to true.
      # - This save connected a show.
      recheck = hls_enabled && (hls_enabled_changed? || @connected)

      # The eligibility check gets the show from Apple. If the check cannot
      # get the show, return false. The feed then stops the save.
      # A show that is not eligible is not an error.
      return false if recheck && !refresh_hls_eligibility(hls)

      hls.enabled = hls_enabled
      hls.save!
      true
    end

    private

    def submitted?(name)
      @submitted.key?(name)
    end

    def cast(name, value)
      BOOLEANS.include?(name) ? !!ActiveModel::Type::Boolean.new.cast(value) : value.to_s
    end

    def delivery_submitted?
      deliverable? && submitted?(:delivery)
    end

    def hls_submitted?
      hls_available? && submitted?(:hls_enabled)
    end

    def mapped_binding_id
      delivery.to_i if delivery.match?(/\A\d+\z/)
    end

    # The binding the saved config points at. Nil for no config, or one not
    # saved yet.
    def saved_binding_id
      config&.show_feed_binding_id_in_database
    end

    # The other feed's binding the saved config points at.
    def saved_mapped_binding
      return if saved_binding_id.nil? || saved_binding_id == binding&.id

      Apple::ShowFeedBinding.includes(:feed).find_by(id: saved_binding_id)
    end

    # Point the feed's config at the submitted binding, or remove it. The
    # config saves with the feed. Read disconnects? first, since saving the
    # config changes the saved delivery it compares against before the feed
    # disconnects. The submitted connection is kept, so a failed save
    # re-renders it rather than a blank one that would disconnect when
    # resubmitted with a delivery that doesn't.
    def apply_delivery
      if delivery_submitted?
        @disconnecting = disconnects?

        if delivery.blank?
          config&.mark_for_destruction
        elsif own_show?
          point_config_at(connection_binding) if connection.present? && !binding&.other_feed_config
        elsif mapped_binding
          point_config_at(mapped_binding)
        end
      end

      apply_config_flags
    end

    def point_config_at(binding)
      config = self.config || feed.build_delegated_delivery_config
      config.show_feed_binding = binding unless binding.persisted? && config.show_feed_binding_id == binding.id
    end

    def apply_config_flags
      return if config.nil? || config.marked_for_destruction?

      config.publish_enabled = publish_enabled if submitted?(:publish_enabled)
      config.sync_blocks_rss = sync_blocks_rss if submitted?(:sync_blocks_rss)
    end

    def delivery_requirements
      if own_show?
        if connection.blank?
          errors.add(:connection, :blank)
        elsif (other = binding&.other_feed_config)
          label = other.feed&.label || "another feed"
          errors.add(:connection, :delegated_elsewhere, label: label)
        end
      elsif delivery.present? && !mapped_binding
        errors.add(:delivery, :not_connectable)
      end
    end

    def connection_change
      return unless connectable?

      if @disconnecting
        :disconnect if binding
      elsif connection_changed?
        connection.present? ? :connect : :disconnect
      end
    end

    def connection_binding
      @connection_binding ||= binding || Apple::ShowFeedBinding.new(feed: feed)
    end

    def connection_changed(binding)
      binding.errors.full_messages.each { |message| errors.add(:connection, message) }
      return false if binding.errors.any?

      feed.association(:apple_show_feed_binding).reset
      @connection_binding = nil
      true
    end

    def refresh_hls_eligibility(hls)
      hls.refresh_eligibility
      true
    rescue => error
      Rails.logger.error("Unable to check Apple HLS eligibility", feed_id: feed.id, apple_show_id: binding.apple_show_id, error: error)
      errors.add(:hls_enabled, :eligibility_unavailable)
      false
    end
  end
end
