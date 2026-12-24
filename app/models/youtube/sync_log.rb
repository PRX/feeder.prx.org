# frozen_string_literal: true

module Youtube
  # The video an episode has on a channel, and what YouTube last said of it:
  # external_id is the video, external_show_id the channel.
  class SyncLog < ::SyncLog
    with_options if: -> { feeder_type == "episodes" } do
      validates :external_show_id, presence: true
    end

    def self.sti_name
      "youtube"
    end

    def self.log!(attrs)
      super(attrs.merge(integration: :youtube))
    end
  end
end
