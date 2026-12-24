# frozen_string_literal: true

class AddHeartbeatAtToPublishingQueueItems < ActiveRecord::Migration[8.1]
  def change
    add_column :publishing_queue_items, :heartbeat_at, :datetime
  end
end
