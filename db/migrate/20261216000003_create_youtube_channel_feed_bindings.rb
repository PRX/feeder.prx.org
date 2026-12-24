class CreateYoutubeChannelFeedBindings < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_channel_feed_bindings do |t|
      t.references :feed, null: false, index: {unique: true}, foreign_key: true
      t.references :credential, null: false, foreign_key: {to_table: :youtube_credentials}
      t.string :channel_id, null: false
      t.string :playlist_id
      t.string :playlist_title
      t.timestamps
    end
  end
end
