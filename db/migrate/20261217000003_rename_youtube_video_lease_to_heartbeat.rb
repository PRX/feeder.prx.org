# frozen_string_literal: true

# An upload is owned by its job and kept by a heartbeat, as a pipeline is.
class RenameYoutubeVideoLeaseToHeartbeat < ActiveRecord::Migration[8.1]
  def change
    rename_column :youtube_videos, :lock_token, :job_id
    rename_column :youtube_videos, :locked_until, :heartbeat_at
  end
end
