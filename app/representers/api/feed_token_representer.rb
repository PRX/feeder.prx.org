class Api::FeedTokenRepresenter < Roar::Decorator
  include Roar::JSON
  include Api::TimeFormat

  property :label
  property :token
  property :expires_at, as: :expires
end
