# frozen_string_literal: true

# Made for kids and paid promotion are a podcast's answers, and an episode's
# where it has its own, as its AI-generated content is. They were options of
# a YouTube feed and its episodes.
class MoveContentDeclarationsToPodcastsAndEpisodes < ActiveRecord::Migration[8.1]
  def change
    %i[podcasts episodes].each do |table|
      add_column table, :made_for_kids, :boolean
      add_column table, :paid_product_placement, :boolean
    end

    remove_column :youtube_configs, :made_for_kids, :boolean, null: false, default: false
    remove_column :youtube_configs, :paid_product_placement, :boolean, null: false, default: false
    remove_column :youtube_episode_configs, :made_for_kids, :boolean
    remove_column :youtube_episode_configs, :paid_product_placement, :boolean
  end
end
