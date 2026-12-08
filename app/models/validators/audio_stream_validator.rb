class AudioStreamValidator < ActiveModel::EachValidator
  include HttpUtil

  def self.skip_validation?
    Rails.env.test?
  end

  def validate_each(rec, attr, val)
    return if self.class.skip_validation?

    if val.present? && HttpUrlValidator.http_url?(val) && (rec.new_record? || rec.changes[attr].present?)
      res = memoize_http_get(val)

      if res.nil? || !res.is_a?(Net::HTTPSuccess)
        rec.errors.add(attr, :unreachable, message: "not http reachable")
      elsif !res.content_type.to_s.downcase.starts_with?("audio")
        rec.errors.add(attr, :not_audio, message: "not audio")
      else
        rec.url_type = detect_url_type(val, res.each_header.to_h)
      end
    end
  end

  private

  def memoize_http_get(url)
    if @last_http_get == url
      @last_http_res
    else
      @last_http_get = url
      @last_http_res = http_get(url, range: "bytes=0-1", readbody: false)
    end
  end

  def detect_url_type(url, headers)
    if headers["server"].to_s.downcase.starts_with?("icecast")
      "icecast"
    elsif headers.keys.any? { |k| k.starts_with?("icy-") }
      "icecast"
    elsif headers["content-range"].present? && !url.include?(".m3u8")
      # TERRIBLE ASSUMPTION: anything that responds to range requests and
      # isn't an m3u8 is a static file
      "static"
    else
      "unknown"
    end
  end
end
