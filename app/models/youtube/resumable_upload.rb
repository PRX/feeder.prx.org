# frozen_string_literal: true

module Youtube
  # Sends a video's file from S3 to YouTube in chunks, with Google's resumable
  # upload protocol. The session and the bytes sent are saved on the video, so
  # another worker can carry on where this one stopped.
  class ResumableUpload
    UPLOAD_URL = "https://youtube.googleapis.com/upload/youtube/v3/videos"
    PARTS = "snippet,status,paidProductPlacementDetails"
    # Google requires a multiple of 256 KB for every chunk but the last
    CHUNK_SIZE = 16.megabytes

    # The session is gone, and the upload has to start again
    class SessionExpired < StandardError; end

    # Another worker took over the upload
    class LeaseLost < StandardError; end

    attr_reader :video, :source, :s3_client, :chunk_size

    def initialize(video, s3_client:, chunk_size: CHUNK_SIZE)
      @video = video
      @source = video.source
      @s3_client = s3_client
      @chunk_size = chunk_size
    end

    # Upload until YouTube has the whole file or the deadline passes. True
    # once the upload has finished.
    def run(deadline:)
      offset = video.upload_session_uri.present? ? confirmed_offset : start_session

      while offset && Time.current < deadline
        sent = send_chunk(offset)
        # sending the same bytes again would only spin until the deadline
        raise Youtube::ApiError.new("YouTube did not take any of the upload", status: 503) if sent && sent <= offset

        offset = sent
        raise LeaseLost unless offset.nil? || video.record_progress(offset)
      end

      offset.nil?
    end

    private

    def size
      video.source_size
    end

    def start_session
      bytes = s3_client.head_object(bucket: bucket, key: source.path).content_length
      metadata = Youtube::Metadata.new(video.episode, video.feed)
      privacy = initial_privacy

      res = connection.post(UPLOAD_URL) do |req|
        req.params = {uploadType: "resumable", part: PARTS, notifySubscribers: video.feed.youtube_config.notify_subscribers}
        req.headers.update(authorization)
        req.headers["Content-Type"] = "application/json; charset=UTF-8"
        req.headers["X-Upload-Content-Length"] = bytes.to_s
        req.headers["X-Upload-Content-Type"] = content_type
        req.body = metadata.insert_body(privacy_status: privacy).to_json
      end
      raise Youtube::ApiError.from_response(res.status, res.body) unless res.status == 200 && res.headers["Location"].present?

      video.update!(
        status: :uploading,
        upload_session_uri: res.headers["Location"],
        bytes_uploaded: 0,
        source_size: bytes,
        metadata_digest: metadata.digest,
        privacy_status: privacy
      )
      0
    end

    # A video is private until its episode is released in the feed
    def initial_privacy
      released = Episode.in_feed(video.feed).exists?(id: video.episode_id)
      released ? video.feed.youtube_config.privacy_status : "private"
    end

    # Ask YouTube how much of the file it has, since a chunk that failed
    # here may still have arrived there
    def confirmed_offset
      next_offset(put("", "Content-Length" => "0", "Content-Range" => "bytes */#{size}"))
    end

    def send_chunk(offset)
      last = [offset + chunk_size, size].min - 1
      body = s3_client.get_object(bucket: bucket, key: source.path, range: "bytes=#{offset}-#{last}").body.read
      next_offset(put(body, "Content-Type" => content_type, "Content-Range" => "bytes #{offset}-#{last}/#{size}"))
    end

    # The next byte YouTube needs, or nil once it has the whole file
    def next_offset(res)
      case res.status
      when 200, 201
        finish(res)
        nil
      when 308
        last = res.headers["Range"].to_s[/-(\d+)\z/, 1]
        last ? last.to_i + 1 : 0
      when 404
        raise SessionExpired
      else
        raise Youtube::ApiError.from_response(res.status, res.body)
      end
    end

    def finish(res)
      resource = JSON.parse(res.body.to_s)
      raise JSON::ParserError, "no video id" unless resource.is_a?(Hash) && resource["id"].present?

      video.update!(
        status: :processing,
        video_id: resource["id"],
        upload_session_uri: nil,
        bytes_uploaded: size,
        uploaded_at: Time.current,
        upload_status: resource.dig("status", "uploadStatus"),
        privacy_status: resource.dig("status", "privacyStatus") || video.privacy_status,
        api_response: resource,
        last_checked_at: Time.current,
        last_error: nil,
        error_count: 0,
        retry_after: nil
      )
    rescue JSON::ParserError
      # YouTube repeats its answer when asked again, so the id isn't lost
      raise Youtube::ApiError.new("YouTube finished the upload without returning the video", status: 503)
    end

    def put(body, headers)
      connection.put(video.upload_session_uri) do |req|
        req.headers.update(authorization)
        req.headers.update(headers)
        req.body = body
      end
    end

    def authorization
      {"Authorization" => "Bearer #{video.credential.fresh_access_token}"}
    end

    def content_type
      source.mime_type.to_s.start_with?("video/") ? source.mime_type : "application/octet-stream"
    end

    def bucket
      ENV["FEEDER_STORAGE_BUCKET"]
    end

    def connection
      @connection ||= Faraday.new(request: {open_timeout: 10, timeout: 300}) do |builder|
        builder.adapter Faraday.default_adapter
      end
    end
  end
end
