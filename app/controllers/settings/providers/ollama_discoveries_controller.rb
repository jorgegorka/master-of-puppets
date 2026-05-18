class Settings::Providers::OllamaDiscoveriesController < ApplicationController
  before_action :require_admin

  def create
    probe = Ollama::Discovery.probe
    if probe.nil?
      redirect_to settings_providers_path,
                  alert: "Ollama not detected at #{Ollama::Discovery::DEFAULT_URL}."
      return
    end

    config = ProviderConfig.find_or_initialize_by(provider: "ollama")
    config.update!(
      base_url:      probe[:url],
      default_model: probe[:models].first.to_s,
      enabled:       true
    )
    redirect_to settings_provider_path(config),
                notice: "Ollama enabled (#{probe[:models].size} model(s) detected)."
  end
end
