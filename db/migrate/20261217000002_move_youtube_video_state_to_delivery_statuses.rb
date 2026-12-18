# frozen_string_literal: true

# How far a video has got is on the episode's delivery status, and what
# YouTube says of it on the sync log.
class MoveYoutubeVideoStateToDeliveryStatuses < ActiveRecord::Migration[8.1]
  def change
    remove_index :youtube_videos, [:status, :retry_after]

    change_table :youtube_videos, bulk: true do |t|
      t.remove :status, type: :string, null: false, default: "pending"
      t.remove :api_response, type: :jsonb
      t.remove :upload_status, type: :string
      t.remove :privacy_status, type: :string
      t.remove :rejection_reason, type: :string
      t.remove :last_checked_at, type: :datetime
      t.remove :source_media_resource_id, type: :bigint
      t.remove :source_guid, type: :string
      t.remove :source_size, type: :bigint
    end
  end
end
