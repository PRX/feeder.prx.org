require "test_helper"

describe Youtube::SyncLog do
  it "is the youtube kind of sync log" do
    log = SyncLog.create!(integration: :youtube, feeder_type: :episodes, feeder_id: 123, external_id: "vid1", external_show_id: "UCchannel")

    assert_instance_of Youtube::SyncLog, log
    assert_instance_of Youtube::SyncLog, SyncLog.find(log.id)
    assert_equal [log], SyncLog.youtube.where(id: log.id)
  end

  it "logs a channel's video for an episode" do
    resource = {"id" => "vid1", "status" => {"uploadStatus" => "uploaded"}}
    log = Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: 123, external_id: "vid1", external_show_id: "UCchannel", api_response: resource)

    assert_equal "youtube", log.integration
    assert_equal "vid1", log.external_id
    assert_equal resource, log.reload.api_response
    assert log.updated_at.present?
  end

  it "keeps one log for an episode on a channel" do
    first = Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: 123, external_id: "vid1", external_show_id: "UCchannel")
    again = Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: 123, external_id: "vid2", external_show_id: "UCchannel")
    other = Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: 123, external_id: "vid3", external_show_id: "UCother")

    assert_equal first, again
    assert_equal "vid2", first.reload.external_id
    refute_equal first, other
  end

  it "is apart from other integrations' logs of the episode" do
    megaphone = SyncLog.log!(integration: :megaphone, feeder_type: :episodes, feeder_id: 123, external_id: "mp1")
    youtube = Youtube::SyncLog.log!(feeder_type: :episodes, feeder_id: 123, external_id: "vid1", external_show_id: "UCchannel")

    refute_equal megaphone, youtube
    assert_equal "mp1", megaphone.reload.external_id
  end

  it "needs a channel for an episode's log" do
    log = Youtube::SyncLog.new(feeder_type: :episodes, feeder_id: 123, external_id: "vid1")
    refute log.valid?
    assert log.errors.added?(:external_show_id, :blank)
  end
end
