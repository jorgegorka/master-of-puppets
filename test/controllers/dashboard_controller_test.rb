require "test_helper"

class DashboardControllerTest < ActionDispatch::IntegrationTest
  include ControllerSignInHelpers

  test "GET /dashboard renders rollups, activity, mcp-status, incidents" do
    # Incidents render conditionally on Dashboard::Show#incidents.any? — seed
    # one against a :one-owned chat so the incidents section appears.
    chat = users(:one).chat_sessions.create!(title: "x", model: "claude-haiku-4-5", provider: "anthropic")
    chat.events.create!(action: "message_failed", creator: nil, occurred_at: 1.minute.ago)

    sign_in_as users(:one)
    get root_path
    assert_response :success
    assert_select "[data-controller~='chart']"  # rollups chart containers
    assert_select "#dashboard-rollups"
    assert_select "#dashboard-activity"
    assert_select "#dashboard-mcp-status"
    assert_select "#dashboard-incidents"
  end

  test "dashboard scopes data to current user" do
    sign_in_as users(:member)
    get root_path
    assert_response :success
    # :member owns no chat sessions, scheduled jobs, or missions in fixtures —
    # the unified activity log (replaced the old per-category recent-runs
    # section) should therefore contain no entries.
    assert_select "#dashboard-activity .activity-log__row", false
  end

  test "dashboard incidents are scoped to the current user — does not leak across tenants" do
    # Seed: an incident on a chat owned by users(:member), creator nil.
    other_chat = users(:member).chat_sessions.create!(
      title: "other", model: "claude-haiku-4-5", provider: "anthropic"
    )
    other_chat.events.create!(action: "leaked_message_failed", creator: nil, occurred_at: 1.minute.ago)

    sign_in_as users(:one)
    get root_path
    assert_response :success
    # users(:one) shouldn't see :member's incident
    assert_no_match(/leaked_message_failed/, response.body)
  end
end
