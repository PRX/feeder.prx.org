FactoryBot.define do
  factory :youtube_credential, class: Youtube::Credential do
    account_id { 123 }
    sequence(:channel_id) { |n| "UCchannel#{n}" }
    channel_title { "My Channel" }
    long_uploads_status { "allowed" }
    refresh_token { "refresh-token" }
    access_token { "access-token" }
    access_token_expires_at { 1.hour.from_now }
    scopes { Youtube::Oauth::SCOPE }
    status { "active" }
    connected_by_user_id { 123 }
  end
end
