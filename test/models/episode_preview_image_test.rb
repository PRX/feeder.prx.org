require "test_helper"

describe EpisodePreviewImage do
  let(:episode) { create(:episode) }
  let(:image) { build(:episode_preview_image, episode: episode) }

  it "is kept under the episode, apart from its own image" do
    image.guid = "the-guid"

    assert_equal "#{episode.path}/preview/the-guid/image.png", image.destination_path
    assert_equal "#{episode.base_published_url}/preview/the-guid/image.png", image.published_url
    assert_equal image.published_url, image.url
  end

  it "takes what youtube takes as a image" do
    assert image.valid?

    image.format = "jpeg"
    assert image.valid?

    image.format = "gif"
    refute image.valid?
    assert_equal ["must be a jpeg or png"], image.errors[:format]
  end

  it "needs to be wide enough" do
    image.width = 640
    assert image.valid?

    image.width = 639
    refute image.valid?
    assert_equal ["must be at least 640 pixels"], image.errors[:width]
  end

  it "needs to be small enough to send" do
    image.size = 50.megabytes
    assert image.valid?

    image.size = 50.megabytes + 1
    refute image.valid?
    assert_equal ["must be under 50 megabytes"], image.errors[:size]
  end

  it "is not checked until it is processed" do
    image.assign_attributes(status: "processing", format: nil, width: nil, size: nil)

    assert image.valid?
  end

  it "has its aspect ratio as css writes one" do
    assert_equal "16/9", image.aspect_ratio

    image.assign_attributes(width: 1000, height: 1000)
    assert_equal "1/1", image.aspect_ratio

    image.assign_attributes(width: 1281, height: 720)
    assert_equal "427/240", image.aspect_ratio

    image.assign_attributes(width: nil, height: nil)
    assert_nil image.aspect_ratio
  end

  it "changes digest with the image" do
    other = build(:episode_preview_image, episode: episode, original_url: "test/fixtures/other.png")

    assert_equal Digest::SHA256.hexdigest(image.url), image.digest
    refute_equal image.digest, other.digest
  end

  it "replaces the episode's earlier image" do
    image.save!
    newer = create(:episode_preview_image, episode: episode, original_url: "test/fixtures/other.png", status: "processing")

    assert_equal [newer], episode.reload.preview_images
    assert image.reload.deleted?
    assert image.replaced_at.present?
    assert_equal image, episode.ready_preview_image
  end

  it "is no longer ready once it is deleted" do
    image.save!
    image.destroy

    assert_nil episode.reload.ready_preview_image
  end

  it "publishes the podcast once it is processed" do
    image.status = "processing"
    publishes = 0

    Podcast.stub_any_instance(:publish!, -> { publishes += 1 }) do
      image.save!
      assert_equal 0, publishes

      image.update!(status: "complete")
      assert_equal 1, publishes

      image.update!(size: 100)
      assert_equal 1, publishes
    end
  end

  it "is processed like any other image" do
    image.assign_attributes(status: "created", format: nil, width: nil, height: nil, size: nil)
    image.save!
    task = Tasks::CopyImageTask.create!(owner: image, status: "created", job_id: "1234", result: build(:porter_image_job_results))

    task.update!(status: "complete")

    assert image.reload.status_complete?
    assert_equal "jpeg", image.format
    assert_operator image.width, :>=, 640
  end

  it "is invalid once processed into something youtube does not take" do
    image.assign_attributes(status: "created", format: nil, width: nil, height: nil, size: nil)
    image.save!
    result = build(:porter_image_job_results)
    result[:JobResult][:TaskResults].find { |res| res[:Task] == "Inspect" }[:Inspection][:Image][:Width] = 320
    task = Tasks::CopyImageTask.create!(owner: image, status: "created", job_id: "1234", result: result)

    task.update!(status: "complete")

    assert image.reload.status_invalid?
    assert_nil episode.reload.ready_preview_image
  end
end
