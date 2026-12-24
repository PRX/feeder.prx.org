# representable 3.4 writes JSON without calling as_json, so times need their
# format set here to stay ISO 8601
module Api::TimeFormat
  extend ActiveSupport::Concern

  ISO8601 = ->(value, _options) { value.acts_like?(:time) ? value.iso8601(3) : value }

  included do
    defaults render_filter: ISO8601
  end
end
