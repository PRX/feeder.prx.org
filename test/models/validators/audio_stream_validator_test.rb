require "test_helper"

describe AudioStreamValidator do
  let(:stream) { build_stubbed(:stream_recording) }

  around do |test|
    AudioStreamValidator.stub(:skip_validation?, false) { test.call }
  end

  it "lets other validators handle blank/bad urls" do
    refute stream.url_changed?
    assert stream.valid?

    stream.url = nil
    refute stream.valid?
    assert stream.errors.added?(:url, :blank)

    stream.url = "not-a-url"
    refute stream.valid?
    assert stream.errors.added?(:url, :not_http_url)
  end

  it "requires audio content type" do
    stream.url = "http://some.where/1"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac"})
    assert stream.valid?

    stream.url = "http://some.where/2"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/mpeg"})
    assert stream.valid?

    stream.url = "http://some.where/3"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "text/plain"})
    refute stream.valid?
    assert stream.errors.added?(:url, :not_audio)
  end

  it "sets the url type" do
    assert_nil stream.url_type

    stream.url = "http://some.where/1"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac"})
    assert stream.valid?
    assert_equal "unknown", stream.url_type

    stream.url = "http://some.where/2"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac", content_range: "bytes 0-1/2"})
    assert stream.valid?
    assert_equal "static", stream.url_type

    stream.url = "http://some.where/3.m3u8"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac", content_range: "bytes 0-1/2"})
    assert stream.valid?
    assert_equal "unknown", stream.url_type

    stream.url = "http://some.where/4"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac", server: "Icecast 1.2.3"})
    assert stream.valid?
    assert_equal "icecast", stream.url_type

    stream.url = "http://some.where/5"
    stub_request(:get, stream.url).to_return(status: 200, headers: {content_type: "audio/aac", icy_name: "whatev"})
    assert stream.valid?
    assert_equal "icecast", stream.url_type
  end
end
