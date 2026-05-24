require "test_helper"

class Settings::ProvidersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin    = users(:one)         # bootstrap admin
    @member   = users(:member)      # non-admin
    @provider = provider_configs(:anthropic)
  end

  test "index lists providers (admin)" do
    # Stub the discovery probe so tests don't depend on whether a real
    # Ollama is running on the host machine (WebMock allows localhost).
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { nil }) do
      sign_in_as(@admin)
      get settings_providers_path
    end
    assert_response :success
    assert_includes response.body, "anthropic"
  end

  test "show renders (admin)" do
    sign_in_as(@admin)
    get settings_provider_path(@provider)
    assert_response :success
  end

  test "update changes attributes (admin)" do
    sign_in_as(@admin)
    patch settings_provider_path(@provider),
      params: { provider_config: { base_url: "https://updated.example.com" } }
    assert_redirected_to settings_provider_path(@provider)
    assert_equal "https://updated.example.com", @provider.reload.base_url
  end

  test "non-admin cannot read providers index" do
    sign_in_as(@member)
    get settings_providers_path
    assert_redirected_to root_path
    assert_match(/admin/i, flash[:alert])
  end

  test "non-admin cannot update a provider" do
    @provider.update!(api_key: "real-secret")
    sign_in_as(@member)
    patch settings_provider_path(@provider),
      params: { provider_config: { api_key: "leaked" } }
    assert_redirected_to root_path
    assert_equal "real-secret", @provider.reload.api_key
  end

  test "blank api_key does not clobber the stored value" do
    sign_in_as(@admin)
    @provider.update!(api_key: "real-secret")
    original = @provider.reload.api_key
    patch settings_provider_path(@provider), params: {
      provider_config: {
        api_key:       "",
        base_url:      "https://example.test",
        default_model: @provider.default_model,
        enabled:       "1"
      }
    }
    assert_equal original, @provider.reload.api_key
    assert_equal "https://example.test", @provider.reload.base_url
  end

  test "index renders Ollama auto-detect banner when probe finds a reachable host" do
    # No enabled Ollama config in fixtures (it's enabled: false), so the
    # banner is eligible to show.
    probe_result = { url: "http://localhost:11434", models: %w[llama3 mistral] }
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { probe_result }) do
      sign_in_as(@admin)
      get settings_providers_path
    end
    assert_response :success
    # `.ollama-banner` is the structural marker — the rendered copy
    # ("Ollama running at <url>") is what users see when the probe finds
    # a reachable host. Assert on the class so future copy changes don't
    # break the test, and on Enable Ollama so we know the CTA is wired.
    assert_select "section.ollama-banner"
    assert_match(/Ollama running at/, response.body)
    assert_match(/Enable Ollama/, response.body)
  end

  test "index does NOT render the banner once an Ollama config is enabled" do
    provider_configs(:ollama).update!(enabled: true)

    # Even if probe would succeed, the banner must stay hidden. Make probe
    # blow up so the controller's gate (no enabled config => probe) is the
    # only thing that can suppress it.
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { raise "should not be called" }) do
      sign_in_as(@admin)
      get settings_providers_path
    end
    assert_response :success
    assert_select "section.ollama-banner", false
    refute_match(/Enable Ollama/, response.body)
  end

  test "index hides the banner when probe returns nil" do
    with_singleton_method(Ollama::Discovery, :probe, ->(**) { nil }) do
      sign_in_as(@admin)
      get settings_providers_path
    end
    assert_response :success
    assert_select "section.ollama-banner", false
  end
end
