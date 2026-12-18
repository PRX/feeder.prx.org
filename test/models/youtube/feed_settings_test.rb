require "test_helper"

describe Youtube::FeedSettings do
  let(:podcast) { create(:podcast) }
  let(:feed) { podcast.default_feed }
  let(:credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC1") }
  let(:other_credential) { create(:youtube_credential, account_id: podcast.account_id, channel_id: "UC2") }
  let(:playlists_url) { "https://youtube.googleapis.com/youtube/v3/playlists" }
  let(:publishing) { {publish_enabled: "1", privacy_status: "public", on_unpublish: "make_private"} }

  def stub_playlist(id, channel_id: "UC1", title: "My Playlist", status: 200)
    items = channel_id ? [{id: id, snippet: {title: title, channelId: channel_id}, status: {privacyStatus: "public"}}] : []
    stub_request(:get, playlists_url).with(query: hash_including(id: id))
      .to_return(status: status, body: {items: items}.to_json, headers: {"Content-Type" => "application/json"})
  end

  def in_production(&block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new("production"), &block)
  end

  describe "connecting a channel" do
    it "saves the channel and options with the feed" do
      assert feed.update(youtube_settings: publishing.merge(credential_id: credential.id.to_s, category_id: "22"))

      feed.reload
      assert_equal credential, feed.youtube_channel_feed_binding.credential
      assert_equal "UC1", feed.youtube_channel_feed_binding.channel_id
      assert feed.youtube_config.publish_enabled?
      assert_equal "public", feed.youtube_config.privacy_status
      assert feed.youtube_config.on_unpublish_make_private?
      assert_equal "22", feed.youtube_config.category_id
      assert feed.publish_youtube?
    end

    it "connects without publishing" do
      assert feed.update(youtube_settings: {credential_id: credential.id.to_s, publish_enabled: "0", privacy_status: "", on_unpublish: ""})

      assert_equal credential, feed.reload.youtube_channel_feed_binding.credential
      refute feed.youtube_config.publish_enabled?
      assert_nil feed.youtube_config.privacy_status
      assert_nil feed.youtube_config.publish_after
      refute feed.publish_youtube?
    end

    it "requires the privacy choices to publish" do
      feed.title = "Changed"

      refute feed.update(youtube_settings: {credential_id: credential.id.to_s, publish_enabled: "1"})

      assert_predicate feed.youtube_settings.errors[:privacy_status], :present?
      assert_predicate feed.youtube_settings.errors[:on_unpublish], :present?
      refute_equal "Changed", feed.reload.title
      assert_nil feed.youtube_channel_feed_binding
      assert_nil feed.youtube_config
    end

    it "keeps a failed save's selections for the form" do
      refute feed.update(youtube_settings: {credential_id: credential.id.to_s, publish_enabled: "1", privacy_status: "unlisted"})

      settings = feed.youtube_settings
      assert_equal credential.id.to_s, settings.credential_id
      assert_equal "", settings.credential_id_was
      assert settings.credential_id_changed?
      assert settings.publish_enabled
      refute settings.publish_enabled_was
      assert_equal "unlisted", settings.privacy_status
    end

    it "rejects a channel of another account" do
      stranger = create(:youtube_credential, account_id: podcast.account_id + 1)

      refute feed.update(youtube_settings: {credential_id: stranger.id.to_s})

      assert_predicate feed.youtube_settings.errors[:credential_id], :present?
      assert_nil feed.reload.youtube_channel_feed_binding
    end

    it "reports a channel another feed of the podcast publishes to" do
      create(:youtube_channel_feed_binding, feed: create(:public_feed, podcast: podcast, label: "Video"), credential: credential)

      refute feed.update(youtube_settings: {credential_id: credential.id.to_s})

      assert_match(/already used by Video/, feed.youtube_settings.errors[:credential_id].first)
    end

    it "does not connect a new feed" do
      new_feed = podcast.feeds.new(slug: "new", label: "New", youtube_settings: {credential_id: credential.id.to_s})

      refute new_feed.youtube_settings.connectable?
      assert new_feed.save
      assert_nil new_feed.reload.youtube_channel_feed_binding
    end

    it "does not connect podcasts outside the pilot" do
      in_production do
        refute feed.update(youtube_settings: {credential_id: credential.id.to_s})

        assert_predicate feed.youtube_settings.errors[:base], :present?
        assert_nil feed.reload.youtube_channel_feed_binding

        Youtube.stub(:pilot_podcast_ids, [podcast.id]) do
          assert feed.update(youtube_settings: {credential_id: credential.id.to_s})
        end
      end
    end
  end

  describe "a connected feed" do
    before do
      create(:youtube_channel_feed_binding, feed: feed, credential: credential, playlist_id: "PL1", playlist_title: "Saved Playlist")
      create(:youtube_config, feed: feed, category_id: "22")
      feed.reload
    end

    it "reads the saved settings" do
      settings = feed.youtube_settings

      assert settings.connected?
      assert_equal credential, settings.credential
      assert_equal "PL1", settings.playlist_id
      assert_equal "public", settings.privacy_status
      assert_equal "make_private", settings.on_unpublish
      assert_equal "flag", settings.on_media_change
      assert settings.publish_enabled
      assert settings.notify_subscribers
      refute_respond_to settings, :made_for_kids
    end

    it "keeps settings the form did not submit" do
      assert feed.update(youtube_settings: {notify_subscribers: "0"})

      feed.reload
      refute feed.youtube_config.notify_subscribers?
      assert feed.youtube_config.publish_enabled?
      assert_equal "22", feed.youtube_config.category_id
      assert_equal "PL1", feed.youtube_channel_feed_binding.playlist_id
    end

    it "leaves the settings alone on other saves" do
      updated_at = feed.youtube_config.updated_at

      assert feed.update(title: "Changed")

      assert_equal updated_at, feed.reload.youtube_config.updated_at
      assert_equal "PL1", feed.youtube_channel_feed_binding.playlist_id
    end

    it "does not ask youtube about an unchanged playlist" do
      assert feed.update(youtube_settings: {credential_id: credential.id.to_s, playlist_id: "PL1", category_id: ""})

      assert_not_requested :get, playlists_url, query: hash_including({})
      assert_nil feed.reload.youtube_config.category_id
      assert_equal "Saved Playlist", feed.youtube_channel_feed_binding.playlist_title
    end

    it "checks a new playlist with youtube and keeps its title" do
      stub_playlist("PL2", title: "Another Playlist")

      assert feed.update(youtube_settings: {playlist_id: "PL2"})

      binding = feed.reload.youtube_channel_feed_binding
      assert_equal "PL2", binding.playlist_id
      assert_equal "Another Playlist", binding.playlist_title
    end

    it "rejects a playlist of another channel" do
      stub_playlist("PL2", channel_id: "UCsomeone-else")

      refute feed.update(youtube_settings: {playlist_id: "PL2"})

      assert_equal ["is not a playlist of this channel"], feed.youtube_settings.errors[:playlist_id]
      assert_equal "PL2", feed.youtube_settings.playlist_id
      assert_equal "PL1", feed.reload.youtube_channel_feed_binding.playlist_id
    end

    it "rejects a playlist youtube does not have" do
      stub_playlist("PL2", channel_id: nil)

      refute feed.update(youtube_settings: {playlist_id: "PL2"})

      assert_equal "PL1", feed.reload.youtube_channel_feed_binding.playlist_id
    end

    it "keeps the saved playlist when youtube cannot be asked" do
      stub_playlist("PL2", status: 500)

      refute feed.update(youtube_settings: {playlist_id: "PL2"})

      assert_match(/could not be checked/, feed.youtube_settings.errors[:playlist_id].first)
      assert_equal "PL1", feed.reload.youtube_channel_feed_binding.playlist_id
    end

    it "removes the playlist" do
      assert feed.update(youtube_settings: {playlist_id: ""})

      binding = feed.reload.youtube_channel_feed_binding
      assert_nil binding.playlist_id
      assert_nil binding.playlist_title
    end

    it "drops the saved playlist with its channel" do
      assert feed.update(youtube_settings: {credential_id: other_credential.id.to_s, playlist_id: "PL1"})

      binding = feed.reload.youtube_channel_feed_binding
      assert_equal "UC2", binding.channel_id
      assert_nil binding.playlist_id
      assert_not_requested :get, playlists_url, query: hash_including({})
    end

    it "only publishes to a new channel what is released from then on" do
      feed.youtube_config.update_column(:publish_after, 1.month.ago)

      assert feed.update(youtube_settings: {credential_id: other_credential.id.to_s})

      assert_operator feed.reload.youtube_config.publish_after, :>, 1.minute.ago
    end

    it "keeps publishing from the same start when other options change" do
      started = 1.month.ago.round
      feed.youtube_config.update_column(:publish_after, started)

      assert feed.update(youtube_settings: {credential_id: credential.id.to_s, privacy_status: "unlisted"})

      assert_equal started, feed.reload.youtube_config.publish_after
    end

    it "disconnects the channel, keeping the options with publishing off" do
      assert feed.update(youtube_settings: {credential_id: "", publish_enabled: "1"})

      feed.reload
      assert_nil feed.youtube_channel_feed_binding
      refute feed.youtube_config.publish_enabled?
      assert_equal "public", feed.youtube_config.privacy_status
      refute feed.publish_youtube?
      refute credential.reload.in_use?
    end

    it "does not publish through a credential that needs reconnecting" do
      assert feed.publish_youtube?

      credential.mark_revoked!

      refute feed.reload.publish_youtube?
    end

    it "does not publish podcasts outside the pilot" do
      in_production do
        refute feed.publish_youtube?

        Youtube.stub(:pilot_podcast_ids, [podcast.id]) do
          assert feed.publish_youtube?
        end
      end
    end
  end
end
