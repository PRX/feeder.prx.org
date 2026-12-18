require "test_helper"

describe Youtube::Thumbnail do
  let(:episode) { create(:episode) }
  let(:thumbnail) { build(:youtube_thumbnail, episode: episode) }

  it "is kept under the episode, apart from its own image" do
    thumbnail.guid = "the-guid"

    assert_equal "#{episode.path}/youtube/the-guid/image.png", thumbnail.destination_path
    assert_equal "#{episode.base_published_url}/youtube/the-guid/image.png", thumbnail.published_url
    assert_equal thumbnail.published_url, thumbnail.url
  end

  it "takes what youtube takes as a thumbnail" do
    assert thumbnail.valid?

    thumbnail.format = "jpeg"
    assert thumbnail.valid?

    thumbnail.format = "gif"
    refute thumbnail.valid?
    assert_equal ["must be a jpeg or png"], thumbnail.errors[:format]
  end

  it "needs to be wide enough" do
    thumbnail.width = 640
    assert thumbnail.valid?

    thumbnail.width = 639
    refute thumbnail.valid?
    assert_equal ["must be at least 640 pixels"], thumbnail.errors[:width]
  end

  it "needs to be small enough to send" do
    thumbnail.size = 50.megabytes
    assert thumbnail.valid?

    thumbnail.size = 50.megabytes + 1
    refute thumbnail.valid?
    assert_equal ["must be under 50 megabytes"], thumbnail.errors[:size]
  end

  it "is not checked until it is processed" do
    thumbnail.assign_attributes(status: "processing", format: nil, width: nil, size: nil)

    assert thumbnail.valid?
  end

  it "changes digest with the image" do
    other = build(:youtube_thumbnail, episode: episode, original_url: "test/fixtures/other.png")

    assert_equal Digest::SHA256.hexdigest(thumbnail.url), thumbnail.digest
    refute_equal thumbnail.digest, other.digest
  end

  it "replaces the episode's earlier thumbnail" do
    thumbnail.save!
    newer = create(:youtube_thumbnail, episode: episode, original_url: "test/fixtures/other.png", status: "processing")

    assert_equal [newer], episode.reload.youtube_thumbnails
    assert thumbnail.reload.deleted?
    assert thumbnail.replaced_at.present?
    assert_equal thumbnail, episode.ready_youtube_thumbnail
  end

  it "is no longer ready once it is deleted" do
    thumbnail.save!
    thumbnail.destroy

    assert_nil episode.reload.ready_youtube_thumbnail
  end

  it "publishes the podcast once it is processed" do
    thumbnail.status = "processing"
    publishes = 0

    Podcast.stub_any_instance(:publish!, -> { publishes += 1 }) do
      thumbnail.save!
      assert_equal 0, publishes

      thumbnail.update!(status: "complete")
      assert_equal 1, publishes

      thumbnail.update!(size: 100)
      assert_equal 1, publishes
    end
  end

  it "is processed like any other image" do
    thumbnail.assign_attributes(status: "created", format: nil, width: nil, height: nil, size: nil)
    thumbnail.save!
    task = Tasks::CopyImageTask.create!(owner: thumbnail, status: "created", job_id: "1234", result: build(:porter_image_job_results))

    task.update!(status: "complete")

    assert thumbnail.reload.status_complete?
    assert_equal "jpeg", thumbnail.format
    assert_operator thumbnail.width, :>=, 640
  end

  it "is invalid once processed into something youtube does not take" do
    thumbnail.assign_attributes(status: "created", format: nil, width: nil, height: nil, size: nil)
    thumbnail.save!
    result = build(:porter_image_job_results)
    result[:JobResult][:TaskResults].find { |res| res[:Task] == "Inspect" }[:Inspection][:Image][:Width] = 320
    task = Tasks::CopyImageTask.create!(owner: thumbnail, status: "created", job_id: "1234", result: result)

    task.update!(status: "complete")

    assert thumbnail.reload.status_invalid?
    assert_nil episode.reload.ready_youtube_thumbnail
  end
end
