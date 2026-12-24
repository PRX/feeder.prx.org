# frozen_string_literal: true

# An episode's description for where HTML can't be shown, such as YouTube,
# when one is written apart from the episode's own
class AddPlainTextDescriptionToEpisodes < ActiveRecord::Migration[8.1]
  def change
    add_column :episodes, :plain_text_description, :text
  end
end
