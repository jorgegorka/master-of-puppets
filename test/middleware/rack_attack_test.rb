require "test_helper"

# End-to-end coverage for the Rack::Attack throttles defined in
# config/initializers/rack_attack.rb. We exercise the middleware via
# real HTTP requests against /session and /v1/responses so the assertions
# match the behaviour an external client would see.
class RackAttackTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @user.update!(password: "supersecret123")
  end

  test "Rack::Attack is enabled in test env" do
    assert Rack::Attack.enabled, "Rack::Attack should be enabled in test"
  end

  test "/session POST is throttled after 5 attempts per minute from the same IP" do
    limit = Rack::Attack::SIGN_IN_LIMIT

    (limit + 1).times do |i|
      post session_path, params: { email: @user.email, password: "wrong" }

      if i < limit
        assert_not_equal 429, response.status, "attempt #{i + 1} should not be throttled yet"
      else
        assert_equal 429, response.status, "attempt #{i + 1} should be throttled"
      end
    end
  end

  test "/session throttle is per-IP — a different REMOTE_ADDR is not throttled" do
    limit = Rack::Attack::SIGN_IN_LIMIT

    # Burn through the same-IP quota.
    (limit + 1).times do
      post session_path, params: { email: @user.email, password: "wrong" }
    end
    assert_equal 429, response.status, "same-IP next request should be throttled"

    # A request from a different REMOTE_ADDR uses a different bucket and
    # must NOT be throttled.
    post session_path,
         params:  { email: @user.email, password: "wrong" },
         headers: { "REMOTE_ADDR" => "10.0.0.1" }
    assert_not_equal 429, response.status, "different-IP request should not be throttled"
  end

  test "/v1/* is throttled per-token-prefix after API_V1_LIMIT requests" do
    limit       = Rack::Attack::API_V1_LIMIT
    _record, raw = ApiToken.create_with_secret!(user: @user, name: "CI")
    headers     = {
      "Authorization" => "Bearer #{raw}",
      "Content-Type"  => "application/json"
    }

    # Even though the body is malformed (no model) and the controller
    # returns 400, the request still hits Rack::Attack and ticks the
    # counter — so request `limit + 1` should be a 429.
    (limit + 1).times do |i|
      post "/v1/responses", params: "{}", headers: headers

      if i < limit
        assert_not_equal 429, response.status, "request #{i + 1} should not be throttled"
      else
        assert_equal 429, response.status, "request #{i + 1} should be throttled"
      end
    end
  end

  test "/v1/* throttle is keyed on token prefix — a second token is not throttled" do
    limit = Rack::Attack::API_V1_LIMIT
    _r1, raw1 = ApiToken.create_with_secret!(user: @user, name: "T1")
    _r2, raw2 = ApiToken.create_with_secret!(user: @user, name: "T2")

    # Burn through T1's quota until throttled.
    (limit + 1).times do
      post "/v1/responses",
           params:  "{}",
           headers: { "Authorization" => "Bearer #{raw1}", "Content-Type" => "application/json" }
    end
    assert_equal 429, response.status, "T1 should be throttled after exceeding the limit"

    # T2 uses a different prefix-keyed bucket — its first request should
    # pass through (controller may return 400 for the empty body, but it
    # must NOT be 429).
    post "/v1/responses",
         params:  "{}",
         headers: { "Authorization" => "Bearer #{raw2}", "Content-Type" => "application/json" }
    assert_not_equal 429, response.status, "T2's first request must not inherit T1's throttle"
  end

  # Task 7.15 — path-branched 429 responder. Each branch carries a
  # Retry-After header so OpenAI-compatible SDK clients (and browsers)
  # know how long to back off.

  test "/v1/* throttle returns OpenAI-shape JSON with Retry-After" do
    _record, raw_token = ApiToken.create_with_secret!(user: @user, name: "CI")
    headers = { "Authorization" => "Bearer #{raw_token}", "Content-Type" => "application/json" }

    (Rack::Attack::API_V1_LIMIT + 1).times do |i|
      post "/v1/responses", params: "{}", headers: headers
      next unless i == Rack::Attack::API_V1_LIMIT

      assert_equal 429, response.status
      assert_equal "application/json", response.media_type
      json = JSON.parse(response.body)
      assert_equal "rate_limit_error", json.dig("error", "type")
      assert_equal "rate_limited",     json.dig("error", "code")
      assert response.headers["Retry-After"].present?, "expected Retry-After header on /v1/* 429"
    end
  end

  test "/session throttle returns HTML 429 with Retry-After" do
    (Rack::Attack::SIGN_IN_LIMIT + 1).times do |i|
      post session_path, params: { email: @user.email, password: "wrong" }
      next unless i == Rack::Attack::SIGN_IN_LIMIT

      assert_equal 429, response.status
      assert_equal "text/html", response.media_type
      assert_match(/Too many sign-in attempts/i, response.body)
      assert response.headers["Retry-After"].present?, "expected Retry-After header on /session 429"
    end
  end
end
