class Youtube::EpisodeConfigPolicy < ApplicationPolicy
  def show?
    EpisodePolicy.new(token, resource.episode).show?
  end

  def create_or_update?
    EpisodePolicy.new(token, resource.episode).create_or_update?
  end
end
