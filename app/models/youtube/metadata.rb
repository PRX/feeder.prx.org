# frozen_string_literal: true

module Youtube
  # What YouTube is told about an episode's video. YouTube's policies let
  # feeder shorten or clean what the user wrote only with their consent, which
  # is the feed's fit_metadata option.
  class Metadata
    include TextSanitizer
    include PodcastsHelper

    MAX_TITLE_CHARS = 100
    # Documented in both characters and bytes, so the smaller is kept to
    MAX_DESCRIPTION_BYTES = 5000
    MAX_TAGS_CHARS = 500
    MAX_TAG_CHARS = 100
    FORBIDDEN = /[<>]/
    EXCLUDED_TAGS = %w[adfree].freeze

    attr_reader :episode, :feed, :config

    def initialize(episode, feed)
      @episode = episode
      @feed = feed
      @config = feed.youtube_config
    end

    def title
      @title ||= begin
        text = episode.title.to_s
        fit? ? text.gsub(FORBIDDEN, "").squish.truncate(MAX_TITLE_CHARS) : text
      end
    end

    # YouTube takes plain text, so links are written out
    def description
      @description ||= begin
        text = sanitize_text_with_links(episode_description(episode, feed)).to_s
        fit? ? text.gsub(FORBIDDEN, "").truncate_bytes(MAX_DESCRIPTION_BYTES) : text
      end
    end

    # The episode's categories, or else the podcast's, as many as YouTube's
    # limit allows. Its count adds a separator between tags, and quotes around
    # any tag with a space.
    def tags
      @tags ||= begin
        used = 0
        tag_names.take_while do |name|
          used += name.length + (name.include?(" ") ? 2 : 0) + (used.zero? ? 0 : 1)
          used <= MAX_TAGS_CHARS
        end
      end
    end

    # Why YouTube would refuse the video, when feeder may not change it
    def problems
      [].tap do |found|
        found << :title_blank if title.blank?
        found << :title_too_long if title.length > MAX_TITLE_CHARS
        found << :description_too_long if description.bytesize > MAX_DESCRIPTION_BYTES
        found << :forbidden_characters if title.match?(FORBIDDEN) || description.match?(FORBIDDEN)
      end
    end

    def problem_message
      problems.map { |problem| I18n.t(problem, scope: "youtube.metadata.problems") }.to_sentence.upcase_first
    end

    # Changes when anything sent to YouTube does
    def digest
      options = [config.category_id, config.made_for_kids, config.contains_synthetic_media, config.paid_product_placement]
      Digest::SHA256.hexdigest([title, description, tags, options].to_json)
    end

    # The video resource sent with a new upload
    def insert_body(privacy_status:)
      {
        snippet: {title: title, description: description, tags: tags, categoryId: config.category_id}.compact,
        status: {
          privacyStatus: privacy_status,
          selfDeclaredMadeForKids: config.made_for_kids,
          containsSyntheticMedia: config.contains_synthetic_media
        },
        paidProductPlacementDetails: {hasPaidProductPlacement: config.paid_product_placement}
      }
    end

    # An update replaces every writable property of the parts it sends, so
    # what feeder doesn't manage is carried over from YouTube's copy.
    def update_body(current, privacy_status:)
      kept = (current["snippet"] || {}).slice("categoryId", "defaultLanguage", "defaultAudioLanguage")

      {
        "id" => current["id"],
        "snippet" => kept.merge(insert_body(privacy_status: privacy_status)[:snippet].stringify_keys),
        "status" => status_body(current, privacy_status: privacy_status)["status"],
        "paidProductPlacementDetails" => {"hasPaidProductPlacement" => config.paid_product_placement}
      }
    end

    # The update that only changes who can see the video
    def status_body(current, privacy_status:)
      kept = (current["status"] || {}).slice("embeddable", "license", "publicStatsViewable")

      {
        "id" => current["id"],
        "status" => kept.merge(
          "privacyStatus" => privacy_status,
          "selfDeclaredMadeForKids" => config.made_for_kids,
          "containsSyntheticMedia" => config.contains_synthetic_media
        )
      }
    end

    private

    def fit?
      config.fit_metadata?
    end

    # YouTube drops single characters and tags over its length itself
    def tag_names
      names = episode.categories.presence || episode.podcast&.categories || []
      names.map { |name| name.to_s.gsub(FORBIDDEN, "").squish }
        .reject { |name| name.length < 2 || name.length > MAX_TAG_CHARS || EXCLUDED_TAGS.include?(name.downcase) }
        .uniq(&:downcase)
    end
  end
end
