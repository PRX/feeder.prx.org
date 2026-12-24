class CreateYoutubeConfigs < ActiveRecord::Migration[8.1]
  def change
    create_table :youtube_configs do |t|
      t.references :feed, null: false, index: {unique: true}, foreign_key: true
      t.boolean :publish_enabled, null: false, default: false
      t.datetime :publish_after
      t.string :privacy_status
      t.string :on_unpublish
      t.string :on_media_change, null: false, default: "flag"
      t.string :category_id
      t.boolean :notify_subscribers, null: false, default: true
      t.timestamps
    end
  end
end
