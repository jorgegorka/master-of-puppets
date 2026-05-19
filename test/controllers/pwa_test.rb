require "test_helper"

class PwaTest < ActionDispatch::IntegrationTest
  test "manifest is served as branded JSON" do
    get pwa_manifest_path(format: :json)
    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Master of Puppets", json["name"]
    assert_equal "MoP", json["short_name"]
    assert_equal "standalone", json["display"]
    assert_equal "/", json["start_url"]
  end

  test "service worker is served as JavaScript" do
    get pwa_service_worker_path, headers: { "Accept" => "text/javascript" }
    assert_response :success
    assert_match "CACHE_NAME", response.body
    # H9 — special-cases /v1/* (bearer-authenticated API).
    assert_match "/v1/", response.body
    # H9 — bypasses requests carrying an Authorization header.
    assert_match "Authorization", response.body
  end

  test "service worker cache name carries a deploy fingerprint" do
    get pwa_service_worker_path, headers: { "Accept" => "text/javascript" }
    # mop-shell-<fingerprint>
    assert_match(/mop-shell-[a-z0-9-]+/i, response.body)
  end
end
