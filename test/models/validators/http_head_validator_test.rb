require "test_helper"

class HttpHeadValidatorModel
  include ActiveModel::Model
  attr_accessor :url
  validates :url, presence: true, http_url: true, http_head: /audio\/.+/
  def new_record?
    true
  end
end

describe HttpHeadValidator do
  let(:rec) { HttpHeadValidatorModel.new }

  around do |test|
    HttpHeadValidator.stub(:skip_validation?, false) { test.call }
  end

  it "lets other validators handle blank/bad urls" do
    rec.url = nil
    refute rec.valid?
    assert rec.errors.added?(:url, :blank)

    rec.url = "not-a-url"
    refute rec.valid?
    assert rec.errors.added?(:url, :not_http_url)
  end

  it "validates 200s and content types" do
    rec.url = "http://some.where/1"
    stub_request(:head, rec.url).to_return(status: 200, headers: {content_type: "audio/aac"})
    assert rec.valid?

    rec.url = "http://some.where/2"
    stub_request(:head, rec.url).to_return(status: 200, headers: {content_type: "text/plain"})
    refute rec.valid?
    assert rec.errors.added?(:url, :invalid_content_type)

    rec.url = "http://some.where/3"
    stub_request(:head, rec.url).to_return(status: 404)
    refute rec.valid?
    assert rec.errors.added?(:url, :unreachable)

    rec.url = "http://some.where/4"
    stub_request(:head, rec.url).to_return(status: 302, headers: {location: "http://some.where/5"})
    stub_request(:head, "http://some.where/5").to_return(status: 200, headers: {content_type: "audio/mpeg"})
    assert rec.valid?
  end
end
