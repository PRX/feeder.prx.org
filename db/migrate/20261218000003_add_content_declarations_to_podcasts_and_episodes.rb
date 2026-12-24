# frozen_string_literal: true

# Whether AI-generated content is used, it is made for kids, or it has paid
# promotion: a podcast's answers, and an episode's where it has its own
class AddContentDeclarationsToPodcastsAndEpisodes < ActiveRecord::Migration[8.1]
  def change
    %i[podcasts episodes].each do |table|
      add_column table, :ai_content, :boolean
      add_column table, :made_for_kids, :boolean
      add_column table, :paid_product_placement, :boolean
    end
  end
end
