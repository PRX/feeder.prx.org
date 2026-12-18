# frozen_string_literal: true

module Youtube
  # What YouTube is told about an episode's video: what the episode's own
  # YouTube config says, or else the episode's details and the feed's
  # defaults. Nothing the user wrote is shortened or cleaned for them.
  class Metadata
    include TextSanitizer

    MAX_TITLE_CHARS = 100
    # Documented in both characters and bytes, so the smaller is kept to
    MAX_DESCRIPTION_BYTES = 5000
    MAX_TAGS_CHARS = 500
    MAX_TAG_CHARS = 100
    FORBIDDEN = /[<>]/
    EXCLUDED_TAGS = %w[adfree].freeze

    attr_reader :episode, :feed, :config, :episode_config

    def initialize(episode, feed)
      @episode = episode
      @feed = feed
      @config = feed.youtube_config
      @episode_config = episode.youtube_config
    end

    # A video has its episode's title
    def title
      episode.title.to_s
    end

    # The plain text description written for the episode, or else its own as plain text
    def description
      @description ||= episode_config&.description.presence || default_description
    end

    # YouTube takes plain text, so lists, breaks and links are written out.
    # The feed's footer is set apart from the episode's description.
    def default_description
      [episode.description_with_default, feed.episode_footer]
        .map { |html| sanitize_text_with_links(html) }.compact_blank.join("\n\n")
    end

    # Each is what the episode, or else its podcast, declares of its content.
    # One that neither has answered is sent as no.
    def made_for_kids
      !!episode.made_for_kids_with_default
    end

    def paid_product_placement
      !!episode.paid_product_placement_with_default
    end

    # The category chosen for the episode's video, or else its feed's
    def category_id
      episode_config&.category_id.presence || config.category_id
    end

    # YouTube's altered or synthetic content is their AI-generated content
    def contains_synthetic_media
      !!episode.ai_content_with_default
    end

    # Whether YouTube tells the channel's subscribers of an upload is the feed's to say
    def notify_subscribers
      config.notify_subscribers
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

    # Why YouTube would refuse the video
    def problems
      [].tap do |found|
        found << :title_blank if title.blank?
        found << :title_too_long if title.length > MAX_TITLE_CHARS
        found << :description_too_long if description.bytesize > MAX_DESCRIPTION_BYTES
        found << :forbidden_characters if title.match?(FORBIDDEN) || description.match?(FORBIDDEN)
      end
    end

    # Whether a plain text description would have to be written for YouTube to take it
    def description_problem?
      description.bytesize > MAX_DESCRIPTION_BYTES || description.match?(FORBIDDEN)
    end

    def problem_message
      problems.map { |problem| I18n.t(problem, scope: "youtube.metadata.problems") }.to_sentence.upcase_first
    end

    # Changes when anything sent to YouTube does
    def digest
      options = [category_id, made_for_kids, contains_synthetic_media, paid_product_placement]
      Digest::SHA256.hexdigest([title, description, tags, options].to_json)
    end

    # The video resource sent with a new upload
    def insert_body(privacy_status:)
      {
        snippet: {title: title, description: description, tags: tags, categoryId: category_id}.compact,
        status: {
          privacyStatus: privacy_status,
          selfDeclaredMadeForKids: made_for_kids,
          containsSyntheticMedia: contains_synthetic_media
        },
        paidProductPlacementDetails: {hasPaidProductPlacement: paid_product_placement}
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
        "paidProductPlacementDetails" => {"hasPaidProductPlacement" => paid_product_placement}
      }
    end

    # The update that only changes who can see the video
    def status_body(current, privacy_status:)
      kept = (current["status"] || {}).slice("embeddable", "license", "publicStatsViewable")

      {
        "id" => current["id"],
        "status" => kept.merge(
          "privacyStatus" => privacy_status,
          "selfDeclaredMadeForKids" => made_for_kids,
          "containsSyntheticMedia" => contains_synthetic_media
        )
      }
    end

    private

    # YouTube drops single characters and tags over its length itself
    def tag_names
      names = episode.categories.presence || episode.podcast&.categories || []
      names.map { |name| name.to_s.gsub(FORBIDDEN, "").squish }
        .reject { |name| name.length < 2 || name.length > MAX_TAG_CHARS || EXCLUDED_TAGS.include?(name.downcase) }
        .uniq(&:downcase)
    end
  end
end
