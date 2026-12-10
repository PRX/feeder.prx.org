require "active_support/concern"
require "prx/api"
require "net/http"
require "uri"
require "text_sanitizer"

module ImportUtils
  include TextSanitizer
  extend ActiveSupport::Concern

  class HttpError < StandardError
  end

  CREATED = "created".freeze
  STARTED = "started".freeze
  IMPORTING = "importing".freeze
  COMPLETE = "complete".freeze
  ERROR = "error".freeze
  NOT_FOUND = "not_found".freeze
  BAD_TIMINGS = "bad_timings".freeze
  NO_MEDIA = "no_media".freeze
  DUPLICATE = "duplicate".freeze

  ALL_DONE = [COMPLETE, ERROR, NOT_FOUND, BAD_TIMINGS, NO_MEDIA, DUPLICATE]
  ALL_ERRORS = [ERROR, NOT_FOUND, BAD_TIMINGS, NO_MEDIA, DUPLICATE]

  included do
    include Rails.application.routes.url_helpers

    scope :done, -> { where(status: ALL_DONE) }
    scope :undone, -> { where.not(status: ALL_DONE) }
    scope :errors, -> { where(status: ALL_ERRORS) }
  end

  def done?
    ALL_DONE.include?(status)
  end

  def undone?
    !done?
  end

  def errors?
    ALL_ERRORS.include?(status)
  end

  def enclosure_url(entry)
    url = entry[:feedburner_orig_enclosure_link] || enclosure_url_from_entry(entry)
    clean_string(url)
  end

  def clean_title(str)
    clean_string(str)
  end

  # only 'true'/'false' now allowed
  def explicit(str, default = nil)
    explicit = clean_string(str).try(:downcase)

    if %w[true yes explicit].include?(explicit)
      "true"
    elsif %w[false no clean].include?(explicit)
      "false"
    else
      default
    end
  end

  def person(arg)
    return nil if arg.blank?

    email = name = nil
    if arg.is_a?(Hash)
      email = clean_string(arg[:email])
      name = clean_string(arg[:name])
    else
      s = clean_string(arg)
      if (match = s.match(/(.+) \((.+)\)/))
        email = match[1]
        name = match[2]
      else
        name = s
      end
    end

    {name: name, email: email}.with_indifferent_access
  end

  # replace locations, dropping any attributes that would make them invalid
  def import_locations(owner, locations)
    owner.locations.each(&:mark_for_destruction)

    Array(locations).each do |loc|
      loc = loc.as_json.with_indifferent_access
      name = clean_string(loc[:name])&.first(128)
      next if name.blank?

      rel = clean_string(loc[:rel])&.downcase
      rel = "subject" unless Location.rels.key?(rel)
      geo = clean_string(loc[:geo])
      osm = clean_string(loc[:osm])
      country = clean_string(loc[:country])
      location = Location.new(name: name, rel: rel, geo: geo, osm: osm, country: country)
      location.valid?
      location.geo = nil if %i[latitude longitude].any? { |a| location.errors.include?(a) }
      %i[osm country].each { |a| location[a] = nil if location.errors.include?(a) }

      owner.locations.build(location.attributes.slice("name", "rel", "latitude", "longitude", "osm", "country"))
    end
  end

  def clean_filename(path)
    return nil if path.blank?
    path = I18n.transliterate(File.basename(path.strip))
    path = path.gsub(/[^a-zA-Z0-9_\-\.]/, "_")
    path.squeeze("_")
  end

  def clean_string(str)
    return nil if str.blank?
    return str if !str.is_a?(String)
    str.strip
  end

  def clean_yes_no(str)
    ["yes", "true", "1"].include?((clean_string(str) || "").downcase)
  end

  def clean_url(url)
    url = clean_string(url)
    return nil if url.blank?
    return url.to_s if url.is_a?(URI::HTTP) || url.is_a?(URI::HTTPS)
    return url if !url.is_a?(String)

    url = if url.start_with?(/http(s)?:\/\//i)
      url
    elsif url.start_with?("//")
      "https:#{url}"
    else
      "https://#{url}"
    end

    uri = URI.parse(url)
    if uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
      uri.to_s
    end
  rescue URI::InvalidURIError
    nil
  end

  def clean_text(text)
    return nil if text.blank?
    result = remove_feedburner_tracker(text)
    result = remove_podcastchoices_link(result)
    sanitize_html(result)
  end

  def remove_feedburner_tracker(str)
    return nil if str.blank?
    regex = /<img src="http:\/\/feeds\.feedburner\.com.+" height="1" width="1" alt=""\/>/
    str.sub(regex, "").strip
  end

  def remove_podcastchoices_link(str)
    if str.present?
      str.sub(/(<p>)?learn more about your ad choices.+podcastchoices.com\/adchoices\.?(<\/a>)?(<\/p>)?/i, "").strip
    end
  end

  def sanitize_html(text)
    sanitize_white_list(text)
  end

  def files_match?(file, url)
    if file.upload_path
      file.upload_path == url
    else
      filename = URI.parse(url || "").path.split("/").last
      file.filename == filename
    end
  end

  def http_get(url)
    uri = URI.parse(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true if uri.scheme == "https"
    req = Net::HTTP::Get.new(uri)
    req["User-Agent"] = "PRX-Feeder-Import/1.0 (Rails-#{Rails.env})"
    res = http.request(req)

    if res.is_a? Net::HTTPSuccess
      res.body
    else
      raise HttpError.new("bad response from #{HttpUtil.filter_url(url)}")
    end
  end

  def download_file(io, url, redirect_limit = 10)
    raise HttpError.new("too many redirects for #{HttpUtil.filter_url(url)}") if redirect_limit <= 0

    uri = URI.parse(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true if uri.scheme == "https"

    # request_uri keeps the query string
    request = Net::HTTP::Get.new(uri.request_uri)
    request["User-Agent"] = "PRX-Feeder-Import/1.0 (Rails-#{Rails.env})"

    location = nil
    http.request(request) do |response|
      case response
      when Net::HTTPSuccess
        response.read_body { |chunk| io.write chunk }
      when Net::HTTPRedirection
        location = (uri + response["location"]).to_s
      else
        raise HttpError.new("bad response #{response.code} from #{HttpUtil.filter_url(url)}")
      end
    end

    download_file(io, location, redirect_limit - 1) if location
  end

  private

  def enclosure_url_from_entry(entry)
    return nil unless entry.key?(:enclosure)
    entry[:enclosure][:url]
  end
end
