Rails.application.routes.draw do
  prx_auth_routes

  namespace :admin do
    resources :podcasts
    resources :episodes
    root to: "podcasts#index"
  end

  resources :podcasts do
    resource :integrations, only: [:show, :update], controller: :podcast_integrations
    resources :apple_keys, only: [:create, :destroy]
    resources :youtube_credentials, only: [:create, :destroy]
    resource :engagement, only: [:show, :update], controller: :podcast_engagement
    resource :player, only: :show, controller: :podcast_player
    resources :imports, only: [:index, :show, :create]
    resource :planner, only: [:show, :create], controller: :podcast_planner
    resource :stream, only: [:show, :update], controller: :podcast_stream
    resources :clips, only: [:index, :show, :update], controller: :podcast_clips do
      post "attach", on: :member
    end
    resources :feeds, except: [:edit] do
      get "new_megaphone", on: :collection
      resource :apple_connection, only: :show, controller: :feed_apple_connections
      resource :youtube_connection, only: :show, controller: :feed_youtube_connections
    end
    resources :episodes, only: [:index, :create, :new] do
      get "export", on: :collection
    end
    resources :placements_preview, only: [:show]
    resource :metrics, only: [:show], controller: :podcast_metrics do
      get "episode_sparkline"
      get "episode_trend"
      get "score_card"
      get "monthly_downloads"
      get "feeds"
      get "seasons"
      get "countries"
      get "episodes"
      get "agents"
    end
  end

  resources :episodes, except: [:create, :new] do
    get "overview"
    resource :media, only: [:show, :update], controller: :episode_media
    get "media_status", to: "episode_media#status"
    resource :apple_hls_status, only: :show, controller: :episode_apple_hls_statuses
    resource :youtube_status, only: [:show, :update], controller: :episode_youtube_statuses
    resource :youtube_options, only: :show, controller: :episode_youtube_options
    resource :player, only: :show, controller: :episode_player
    resource :transcripts, only: [:show, :update], controller: :episode_transcripts
    resource :metrics, only: [:show], controller: :episode_metrics do
      get "downloads"
      get "score_card"
      get "feeds"
      get "countries"
      get "agents"
    end
  end

  resource :podcast_switcher, only: [:show, :create], controller: :podcast_switcher
  resource :location_search, only: :show
  get "/uploads/signature", to: "uploads#signature", as: :uploads_signature
  get "/auth/youtube/callback", to: "youtube_oauth_callbacks#show", as: :youtube_oauth_callback

  namespace :api do
    scope ":api_version", api_version: "v1", defaults: {format: "hal"} do
      resources :podcasts, except: [:new, :edit] do
        resources :episodes, except: [:new, :edit]
        resources :guids, only: :show, controller: :episodes, id: /[^\/]+/, defaults: {guid_resource: true}
      end
      resources :episodes, except: [:new, :edit]
      resources :feeds, only: [:index]

      get "comatose/series/:series_id", to: "podcasts#show"
      get "comatose/stories/:story_id", to: "episodes#show"

      root to: "base#entrypoint"
      match "*any", via: [:options], to: "base#options"

      resource :authorization, only: [:show] do
        resources :podcasts, except: [:new, :edit], module: :auth do
          resources :episodes, except: [:new, :edit]
          resources :feeds, except: [:new, :edit]
          resources :guids, only: :show, controller: :episodes, id: /[^\/]+/, defaults: {guid_resource: true}
        end

        resources :episodes, except: [:new, :edit], module: :auth
        resource :upload, only: [:show], module: :auth
      end
    end
  end

  get "/.well-known/change-password", to: redirect("https://#{ENV["ID_HOST"]}/.well-known/change-password", status: 302)

  match "/api", via: [:get], to: redirect("/api/v1")
  root "podcasts#index"

  unless Rails.configuration.consider_all_requests_local
    match "/", via: :all, to: "errors#not_allowed"
    match "*unmatched", via: :all, to: "errors#not_found"
  end
end
