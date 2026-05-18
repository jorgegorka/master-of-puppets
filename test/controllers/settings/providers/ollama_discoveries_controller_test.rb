require "test_helper"

class Settings::Providers::OllamaDiscoveriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin  = users(:one)    # bootstrap admin
    @member = users(:member) # non-admin
  end

  test "admin + Ollama detected → enables ProviderConfig and redirects to show" do
    # Pre-existing fixture: ollama (enabled: false). Toggle path covers it.
    config = provider_configs(:ollama)
    assert_not config.enabled?

    probe_result = { url: "http://localhost:11434", models: %w[llama3 mistral] }
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { probe_result }) do
      sign_in_as(@admin)
      post settings_ollama_discovery_path
    end

    assert_redirected_to settings_provider_path(config)
    assert_match(/Ollama enabled/, flash[:notice])
    assert_match(/2 model/, flash[:notice])

    config.reload
    assert config.enabled?
    assert_equal "http://localhost:11434", config.base_url
    assert_equal "llama3", config.default_model
  end

  test "admin + no existing ProviderConfig → creates one" do
    provider_configs(:ollama).destroy!
    assert_nil ProviderConfig.find_by(provider: "ollama")

    probe_result = { url: "http://localhost:11434", models: %w[phi3] }
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { probe_result }) do
      sign_in_as(@admin)
      post settings_ollama_discovery_path
    end

    config = ProviderConfig.find_by!(provider: "ollama")
    assert config.enabled?
    assert_equal "phi3", config.default_model
    assert_redirected_to settings_provider_path(config)
  end

  test "redirects with alert when probe returns empty model list" do
    sign_in_as users(:one)
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { { url: "http://localhost:11434", models: [] } }) do
      assert_no_changes -> { ProviderConfig.where(provider: "ollama", enabled: true).count } do
        post settings_ollama_discovery_path
      end
    end
    assert_redirected_to settings_providers_path
    assert_match(/no models installed/i, flash[:alert])
  end

  test "admin + Ollama unreachable → redirects to index with alert" do
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { nil }) do
      sign_in_as(@admin)
      post settings_ollama_discovery_path
    end

    assert_redirected_to settings_providers_path
    assert_match(/not detected/i, flash[:alert])
  end

  test "non-admin is rejected and config is not touched" do
    config  = provider_configs(:ollama)
    config.update!(default_model: "untouched", enabled: false)

    probe_result = { url: "http://localhost:11434", models: %w[llama3] }
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { probe_result }) do
      sign_in_as(@member)
      post settings_ollama_discovery_path
    end

    assert_redirected_to root_path
    assert_match(/admin/i, flash[:alert])
    config.reload
    assert_equal "untouched", config.default_model
    assert_not config.enabled?
  end

  test "unauthenticated request redirects to sign-in" do
    post settings_ollama_discovery_path
    assert_redirected_to new_session_path
  end
end
