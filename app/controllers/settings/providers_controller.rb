class Settings::ProvidersController < ApplicationController
  before_action :require_admin
  before_action :set_provider, only: %i[show update]

  def index
    @providers = ProviderConfig.order(:provider)
    @ollama_discovery = discover_ollama
  end

  def show
  end

  def update
    @provider.update!(provider_params)
    redirect_to settings_provider_path(@provider), notice: "Saved."
  end

  private
    def set_provider
      @provider = ProviderConfig.find(params[:id])
    end

    # Surface the auto-detect banner only when the admin has no enabled
    # Ollama config yet — once they've adopted it, the banner is just
    # noise. Probe returns nil on any failure (timeout, conn refused, 4xx,
    # malformed body) so the banner silently disappears.
    def discover_ollama
      return nil if @providers.any? { |p| p.provider == "ollama" && p.enabled? }
      Ollama::Discovery.probe
    end

    # Strip a blank :api_key so "leave blank to keep current" doesn't clobber
    # the encrypted value with "" when the form is resubmitted without
    # retyping the key.
    def provider_params
      attrs = params.expect(provider_config: %i[api_key base_url default_model enabled])
      attrs.delete(:api_key) if attrs[:api_key].blank?
      attrs
    end
end
