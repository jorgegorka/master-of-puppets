require "test_helper"

class ChatSessions::PinsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as users(:one)
    @chat = chat_sessions(:one)
  end

  test "create pins the chat and redirects to the index" do
    assert_not @chat.pinned?

    post chat_session_pin_path(@chat)

    assert_redirected_to chat_sessions_path
    assert @chat.reload.pinned?
  end

  test "create is idempotent when the chat is already pinned" do
    @chat.pin

    assert_no_difference -> { ChatSession::Pin.count } do
      post chat_session_pin_path(@chat)
    end

    assert_redirected_to chat_sessions_path
    assert @chat.reload.pinned?
  end

  test "destroy unpins the chat and redirects to the index" do
    @chat.pin
    assert @chat.reload.pinned?

    delete chat_session_pin_path(@chat)

    assert_redirected_to chat_sessions_path
    assert_not @chat.reload.pinned?
  end

  test "pinning is scoped to the current user (foreign chat is 404)" do
    foreign = users(:member).chat_sessions.create!(
      title:    "Their chat",
      model:    "claude-opus-4-7",
      provider: "anthropic"
    )

    post chat_session_pin_path(foreign)

    assert_response :not_found
    assert_not foreign.reload.pinned?
  end
end
