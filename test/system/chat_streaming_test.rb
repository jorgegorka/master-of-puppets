require "application_system_test_case"

# Exercises a chat turn submitted from a real browser through the messages
# controller and ChatSession#ask, asserting the user + assistant turn is
# created server-side.
#
# Harness limitations (why this stops at turn creation rather than asserting
# streamed output):
#   * config/cable.yml uses the `test` ActionCable adapter, which does NOT
#     deliver Turbo Stream broadcasts to a real browser, so the streamed
#     assistant text never reaches the DOM here.
#   * The assistant turn finalizes in a background AdvanceJob enqueued by the
#     server thread; coordinating that across the system-test thread boundary
#     is unreliable.
# The streaming/finalization mechanics (text + tool_use blocks, durable tool
# budget, single :failed event) are covered directly in
# test/models/message/streamable_test.rb. This test owns the piece only a real
# browser can prove: submitting the composer creates the turn.
class ChatStreamingSystemTest < ApplicationSystemTestCase
  setup do
    provider_configs(:anthropic).update!(api_key: "test")
  end

  test "submitting the composer creates the user and assistant turn" do
    stub_llm_adapter_with_completion("Streamed reply from the model.")

    user = User.create!(email: "stream@example.test", password: "supersecret123")
    session = ChatSession.create!(
      user: user, title: "Streaming chat",
      model: "claude-opus-4-7", provider: "anthropic", last_active_at: Time.current
    )

    sign_in(user)

    visit chat_session_path(session)
    assert_text "Streaming chat"

    fill_in "content", with: "Say something"
    click_button "Send"

    # The user bubble is rendered by the controller's turbo_stream response
    # (HTTP, not cable), so this waits for the round-trip to complete.
    assert_text "Say something"

    # ChatSession#ask persisted the user turn and a pending assistant turn.
    assert_equal 2, session.messages.reload.count
    assert session.messages.assistant.exists?,
      "submitting the composer should create the assistant message to advance"
  end
end
