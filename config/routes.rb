Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  # PWA routes (Phase 7)
  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  root "dashboard#show"

  resource :session, only: %i[new create destroy]

  resources :chat_sessions, path: "chat" do
    scope module: :chat_sessions do
      resources :messages, only: %i[create]
      resources :forks,    only: %i[create]
      resource  :archive,  only: %i[create destroy]
      resource  :pin,      only: %i[create destroy]
      resource  :export,   only: %i[show]
    end
  end

  resource :settings, only: %i[show update] do
    scope module: :settings do
      resources :providers, only: %i[index show update] do
        scope module: :providers do
          resource :test, only: %i[create]
          collection do
            resource :ollama_discovery, only: %i[create], controller: "ollama_discoveries"
          end
        end
      end
      resources :api_tokens, only: %i[index new create destroy]
    end
  end

  resource :memory, controller: "memory", only: [ :show ] do
    scope module: :memory do
      resources :files,    only: %i[show update create destroy],
                constraints: { id: %r{[^?]+} }, defaults: { format: :html }
      resources :searches, only: %i[create]
    end
  end

  resource :files, controller: "files", only: [ :show ] do
    scope module: :files do
      resources :nodes, only: %i[index show create update destroy],
                constraints: { id: %r{[^?]+} }, defaults: { format: :html }
    end
  end

  resources :skills, only: %i[index show update] do
    scope module: :skills do
      resource :installation, only: %i[create destroy]
      resource :enablement,   only: %i[create destroy]
    end
  end

  resources :terminals, only: %i[index show new create destroy]

  resources :scheduled_jobs, path: "jobs" do
    scope module: :scheduled_jobs do
      resource  :pause, only: %i[create destroy]
      resources :runs,  only: %i[index show create]
      collection do
        resource :cron_preview, only: :show
      end
    end
  end

  resources :projects, only: %i[index new create edit update destroy] do
    resource :switch, only: %i[create], module: :projects, controller: "switches"
  end

  resources :swarm_missions, path: "swarm/missions" do
    scope module: :swarm_missions do
      resources :assignments,  only: %i[update]
      resource  :cancellation, only: %i[create]
      resource  :start,        only: %i[create]
    end
  end
  resource :swarm_kanban, only: :show, path: "swarm/kanban", controller: "swarm_kanbans"

  resources :agent_profiles, path: "swarm/agents" do
    collection do
      resource :sync, only: %i[create], controller: "agent_profile_syncs", as: :agent_profiles_sync
    end
  end

  resources :mcp_servers do
    scope module: :mcp_servers do
      resource :test,      only: %i[create]
      resource :discovery, only: %i[create]
    end
  end

  # Global Cmd-K / Ctrl-K command palette. Searches across the user's chats,
  # memory files, skills, scheduled jobs, and swarm missions and returns a
  # grouped JSON payload the Stimulus controller renders into the modal.
  resource :command_palette, only: %i[show], controller: "command_palette"

  # OpenAI-compatible API surface (Phase 7). The wire path is `/v1/*` (no `/api`
  # prefix) to match OpenAI's URL shape exactly — clients like Cursor/Continue
  # hardcode `/v1/responses`. The `module: "api/v1"` bridge keeps the
  # controllers under `Api::V1::*` in the codebase so they're filesystem-isolated
  # from web controllers (different base class, no CSRF, no session cookies).
  namespace :v1, module: "api/v1" do
    resource :responses, only: %i[create], controller: "responses"
    # `/v1/chat/completions` — the legacy-but-dominant chat shape that
    # Cursor, Continue, sgpt, and most langchain integrations target. We
    # model it as `scope path: "chat"` + a singular `:completions` resource
    # so the URL hits `POST /v1/chat/completions` (no `:id`), matching
    # OpenAI's wire path exactly.
    scope path: "chat" do
      resource :completions, only: %i[create], controller: "chat_completions"
    end
  end
end
