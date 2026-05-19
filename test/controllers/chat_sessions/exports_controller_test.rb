require "test_helper"

class ChatSessions::ExportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as users(:one)
    @chat = chat_sessions(:one)
  end

  test "exports as Markdown" do
    get chat_session_export_path(@chat, format: :md)
    assert_response :success
    assert_match %r{^text/markdown}, response.media_type.to_s
    assert_match "# #{@chat.title}", response.body
    assert_match "## User", response.body
    assert_includes response.headers["Content-Disposition"].to_s, "attachment"
  end

  test "exports as JSON" do
    get chat_session_export_path(@chat, format: :json)
    assert_response :success
    assert_equal "application/json", response.media_type
    json = JSON.parse(response.body)
    assert_equal @chat.title,  json.dig("chat_session", "title")
    assert_equal @chat.model,  json.dig("chat_session", "model")
    assert json["messages"].is_a?(Array)
    assert_includes response.headers["Content-Disposition"].to_s, "attachment"
  end

  test "returns 413 with JSON hint when conversation exceeds cap" do
    cap = ChatSessions::ExportsController::MAX_EXPORT_MESSAGES
    # Bulk-insert (cap + 1) rows so the count crosses the cap. insert_all
    # bypasses callbacks/validations, which is fine here — we only need the
    # row count to trip the guard.
    now  = Time.current
    rows = Array.new(cap + 1) do |i|
      {
        chat_session_id: @chat.id,
        role:            1,
        content_blocks:  [].to_json,
        status:          2,
        model:           @chat.model,
        provider:        @chat.provider,
        created_at:      now + i,
        updated_at:      now + i
      }
    end
    Message.insert_all(rows)

    get chat_session_export_path(@chat, format: :json)
    assert_response :content_too_large
    json = JSON.parse(response.body)
    assert_equal "payload_too_large", json.dig("error", "type")
    assert_equal "export_too_large",  json.dig("error", "code")
    assert_equal cap, json.dig("error", "limit")
  end

  test "foreign-tenant chat is not visible (404)" do
    # Current.user.chat_sessions.find raises RecordNotFound for cross-tenant
    # ids, which Rails renders as 404 in integration tests.
    foreign = users(:member).chat_sessions.create!(
      title:    "Their chat",
      model:    "claude-opus-4-7",
      provider: "anthropic"
    )
    get chat_session_export_path(foreign, format: :md)
    assert_response :not_found
  end
end
