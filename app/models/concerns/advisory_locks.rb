# frozen_string_literal: true

module AdvisoryLocks
  extend ActiveSupport::Concern

  PODCAST_PUBLISHING_ADVISORY_LOCK_TYPE = 1
  FEED_YOUTUBE_PUBLISHING_ADVISORY_LOCK_TYPE = 2

  def with_advisory_lock(lock_type)
    raise "Cannot lock unpersisted instances" unless persisted? && id.present?
    ActiveRecord::Base.connection.execute("SELECT pg_advisory_lock(#{lock_type}, #{id})")
    ActiveRecord::Base.uncached do
      yield
    end
  ensure
    ActiveRecord::Base.connection.execute("SELECT pg_advisory_unlock(#{lock_type}, #{id})")
  end

  # Take the lock without waiting for it. Returns false, without yielding,
  # when it is already held.
  def try_advisory_lock(lock_type)
    raise "Cannot lock unpersisted instances" unless persisted? && id.present?
    return false unless ActiveRecord::Base.connection.select_value("SELECT pg_try_advisory_lock(#{lock_type}, #{id})")

    begin
      ActiveRecord::Base.uncached do
        yield
      end
      true
    ensure
      ActiveRecord::Base.connection.execute("SELECT pg_advisory_unlock(#{lock_type}, #{id})")
    end
  end
end
