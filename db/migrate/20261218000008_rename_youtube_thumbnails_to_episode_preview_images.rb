# frozen_string_literal: true

# An episode's preview image is shown wherever its video is, so it is the
# episode's own and not YouTube's
class RenameYoutubeThumbnailsToEpisodePreviewImages < ActiveRecord::Migration[8.1]
  def change
    rename_table :youtube_thumbnails, :episode_preview_images

    # the tasks that copied them
    reversible do |dir|
      dir.up { execute "UPDATE tasks SET owner_type = 'EpisodePreviewImage' WHERE owner_type = 'Youtube::Thumbnail'" }
      dir.down { execute "UPDATE tasks SET owner_type = 'Youtube::Thumbnail' WHERE owner_type = 'EpisodePreviewImage'" }
    end
  end
end
