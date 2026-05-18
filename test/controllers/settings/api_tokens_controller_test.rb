require "test_helper"

class Settings::ApiTokensControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin  = users(:one)      # bootstrap admin
    @member = users(:member)   # non-admin
    sign_in_as @admin
  end

  test "index lists current user's tokens" do
    ApiToken.create_with_secret!(user: @admin,  name: "CI")
    ApiToken.create_with_secret!(user: @member, name: "Other")  # cross-tenant

    get settings_api_tokens_path
    assert_response :success
    assert_match "CI", response.body
    assert_no_match(/Other/, response.body)
  end

  test "new renders form" do
    get new_settings_api_token_path
    assert_response :success
  end

  test "create succeeds and surfaces the raw token once" do
    assert_difference -> { @admin.api_tokens.count }, 1 do
      post settings_api_tokens_path, params: { api_token: { name: "CI" } }
    end
    assert_redirected_to settings_api_tokens_path
    follow_redirect!
    # Raw token shape: <8 lowercase alphanumerics>.<32 hex chars>
    assert_match(/[a-z0-9]{8}\.[a-f0-9]{32}/, response.body)
  end

  test "create renders new with errors on blank name" do
    post settings_api_tokens_path, params: { api_token: { name: "" } }
    assert_response :unprocessable_entity
    assert_match "blank", response.body
  end

  test "destroy revokes the token" do
    token = ApiToken.create_with_secret!(user: @admin, name: "CI").first
    assert_difference -> { @admin.api_tokens.count }, -1 do
      delete settings_api_token_path(token)
    end
    assert_redirected_to settings_api_tokens_path
  end

  test "destroy 404s for foreign-tenant token" do
    foreign = ApiToken.create_with_secret!(user: @member, name: "Theirs").first
    delete settings_api_token_path(foreign)
    assert_response :not_found
  end

  test "non-admin is redirected" do
    sign_in_as @member
    get settings_api_tokens_path
    assert_redirected_to root_path
    assert_match(/admin/i, flash[:alert])
  end
end
