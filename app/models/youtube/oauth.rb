# frozen_string_literal: true

module Youtube
  # Google's OAuth 2.0 web server flow, for the client in YOUTUBE_CLIENT_ID.
  class Oauth
    AUTH_URL = "https://accounts.google.com/o/oauth2/v2/auth"
    TOKEN_URL = "https://oauth2.googleapis.com/token"
    REVOKE_URL = "https://oauth2.googleapis.com/revoke"

    # Updating videos and playlists needs more than youtube.upload allows
    SCOPE = "https://www.googleapis.com/auth/youtube"

    # Google's error code, e.g. "invalid_grant" for a revoked refresh token
    class Error < StandardError
      attr_reader :code

      def initialize(code, description = nil)
        @code = code.to_s
        super([code, description].compact_blank.join(": "))
      end

      def invalid_grant?
        code == "invalid_grant"
      end
    end

    Tokens = Struct.new(:access_token, :refresh_token, :expires_at, :scopes, keyword_init: true) do
      def scope?(scope)
        scopes.to_s.split.include?(scope)
      end
    end

    def self.client_id
      ENV["YOUTUBE_CLIENT_ID"]
    end

    def self.client_secret
      ENV["YOUTUBE_CLIENT_SECRET"]
    end

    # offline access returns a refresh token, and consent is always prompted so
    # that reconnecting a channel returns a new one
    def self.authorization_url(state:, redirect_uri:)
      query = {
        client_id: client_id,
        redirect_uri: redirect_uri,
        response_type: "code",
        scope: SCOPE,
        access_type: "offline",
        prompt: "consent",
        state: state
      }
      "#{AUTH_URL}?#{query.to_query}"
    end

    def self.exchange_code(code, redirect_uri:)
      token_request(grant_type: "authorization_code", code: code, redirect_uri: redirect_uri)
    end

    def self.refresh(refresh_token)
      token_request(grant_type: "refresh_token", refresh_token: refresh_token)
    end

    # Takes either token of a grant. Google answers 400 for a token that is
    # already invalid, which leaves nothing to revoke.
    def self.revoke(token)
      res = connection.post(REVOKE_URL, token: token)
      return true if res.success? || res.status == 400

      raise Error.new("http_#{res.status}", parse(res.body)["error_description"])
    rescue Faraday::Error => err
      raise Error.new("connection_failed", err.message)
    end

    def self.token_request(params)
      now = Time.current
      res = connection.post(TOKEN_URL, params.merge(client_id: client_id, client_secret: client_secret))
      body = parse(res.body)
      raise Error.new(body["error"] || "http_#{res.status}", body["error_description"]) unless res.success? && body["access_token"].present?

      Tokens.new(
        access_token: body["access_token"],
        refresh_token: body["refresh_token"],
        expires_at: now + body["expires_in"].to_i.seconds,
        scopes: body["scope"]
      )
    rescue Faraday::Error => err
      raise Error.new("connection_failed", err.message)
    end

    def self.parse(body)
      json = JSON.parse(body.to_s)
      json.is_a?(Hash) ? json : {}
    rescue JSON::ParserError
      {}
    end

    def self.connection
      Faraday.new(request: {open_timeout: 10, timeout: 30}) do |builder|
        builder.request :url_encoded
      end
    end

    private_class_method :token_request, :parse, :connection
  end
end
