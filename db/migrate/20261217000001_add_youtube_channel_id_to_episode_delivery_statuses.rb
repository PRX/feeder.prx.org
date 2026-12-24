# frozen_string_literal: true

class AddYoutubeChannelIdToEpisodeDeliveryStatuses < ActiveRecord::Migration[8.1]
  CONSTRAINT = "youtube_delivery_statuses_require_channel"

  # the constraint is validated outside a transaction, without a write lock
  disable_ddl_transaction!

  def up
    add_column :integrations_episode_delivery_statuses, :youtube_channel_id, :string

    # YouTube is integration 2
    add_check_constraint :integrations_episode_delivery_statuses,
      "integration IS DISTINCT FROM 2 OR youtube_channel_id IS NOT NULL",
      name: CONSTRAINT, validate: false
    validate_check_constraint :integrations_episode_delivery_statuses, name: CONSTRAINT
  end

  def down
    remove_check_constraint :integrations_episode_delivery_statuses, name: CONSTRAINT
    remove_column :integrations_episode_delivery_statuses, :youtube_channel_id
  end
end
