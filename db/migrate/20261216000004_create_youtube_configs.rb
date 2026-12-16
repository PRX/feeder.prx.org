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
      t.boolean :made_for_kids, null: false, default: false
      t.boolean :notify_subscribers, null: false, default: true
      t.boolean :contains_synthetic_media, null: false, default: false
      t.boolean :paid_product_placement, null: false, default: false
      t.timestamps
    end
  end
end
