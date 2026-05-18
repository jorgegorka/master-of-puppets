require "test_helper"

# Concrete subclass exists only so we can exercise Api::V1::BaseController's
# auth filter through a real action. It renders just enough state for the
# tests to assert that Current.user / Current.api_token were populated.
class Api::V1::PingController < Api::V1::BaseController
  def show
    render json: { user_id: Current.user.id, prefix: Current.api_token.prefix }
  end
end

class Api::V1::BaseControllerTest < ActionDispatch::IntegrationTest
  setup do
    Rails.application.routes.disable_clear_and_finalize = true
    Rails.application.routes.draw do
      namespace :api do
        namespace :v1 do
          resource :ping, only: :show, controller: :ping
        end
      end
    end
  end

  teardown do
    Rails.application.routes.disable_clear_and_finalize = false
    Rails.application.reload_routes!
  end

  test "missing Authorization header → 401 OpenAI-shape error" do
    get "/api/v1/ping"
    assert_response :unauthorized
    json = JSON.parse(response.body)
    assert_equal "invalid_request_error", json.dig("error", "type")
    assert_equal "invalid_api_key",       json.dig("error", "code")
    assert_match(/Missing API key/, json.dig("error", "message"))
  end

  test "malformed Authorization header → 401" do
    get "/api/v1/ping", headers: { "Authorization" => "Basic foo" }
    assert_response :unauthorized
    json = JSON.parse(response.body)
    assert_equal "invalid_api_key", json.dig("error", "code")
  end

  test "invalid token → 401 with Invalid API key message" do
    get "/api/v1/ping", headers: bearer_headers("bogus.token")
    assert_response :unauthorized
    json = JSON.parse(response.body)
    assert_equal "invalid_api_key", json.dig("error", "code")
    assert_match(/Invalid API key/, json.dig("error", "message"))
  end

  test "valid token → 200 with Current.user set" do
    _record, raw = issue_api_token!(user: users(:one), name: "CI")
    get "/api/v1/ping", headers: bearer_headers(raw)
    assert_response :success
    json = JSON.parse(response.body)
    assert_equal users(:one).id, json["user_id"]
    assert_equal raw.split(".").first, json["prefix"]
  end

  test "successful auth bumps last_used_at" do
    record, raw = issue_api_token!(user: users(:one), name: "CI")
    record.update_column(:last_used_at, nil)
    get "/api/v1/ping", headers: bearer_headers(raw)
    assert_response :success
    assert_not_nil record.reload.last_used_at
  end

  test "successful auth records a used event" do
    record, raw = issue_api_token!(user: users(:one), name: "CI")
    record.update_column(:last_used_at, nil)
    assert_difference -> { record.events.where(action: "api_token_used").count }, +1 do
      get "/api/v1/ping", headers: bearer_headers(raw)
    end
    assert_response :success
  end

  test "accepts lowercase bearer scheme" do
    _record, raw = issue_api_token!(user: users(:one), name: "CI")
    get "/api/v1/ping", headers: { "Authorization" => "bearer #{raw}" }
    assert_response :success
  end

  test "accepts tab whitespace between scheme and token" do
    _record, raw = issue_api_token!(user: users(:one), name: "CI")
    get "/api/v1/ping", headers: { "Authorization" => "Bearer\t#{raw}" }
    assert_response :success
  end
end
