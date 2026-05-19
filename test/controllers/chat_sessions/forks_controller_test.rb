require "test_helper"

class ChatSessions::ForksControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    sign_in_as(@user)
    @chat_session = chat_sessions(:one)
    # Ensure at least one completed assistant message exists for the fixture chat.
    @assistant = @chat_session.messages.create!(
      role:           :assistant,
      content_blocks: [ { type: "text", text: "Hi" } ],
      status:         :completed,
      model:          @chat_session.model,
      provider:       @chat_session.provider
    )
  end

  test "POST /chat/:id/forks creates a fork and redirects to the child" do
    assert_difference -> { @user.chat_sessions.count }, +1 do
      post chat_session_forks_path(@chat_session, message_id: @assistant.id)
    end

    child = @user.chat_sessions.order(:id).last
    assert_redirected_to chat_session_path(child)
    assert_equal @chat_session.id, child.forked_from_id
  end

  test "GET /chat/:id shows Fork from here on completed assistant messages only" do
    # Add a streaming assistant message — should NOT get a fork button.
    @chat_session.messages.create!(
      role:           :assistant,
      content_blocks: [ { type: "text", text: "in progress" } ],
      status:         :streaming,
      model:          @chat_session.model,
      provider:       @chat_session.provider
    )

    get chat_session_path(@chat_session)
    assert_response :success

    completed_count   = @chat_session.messages.where(role: :assistant, status: :completed).count
    fork_button_count = response.body.scan("Fork from here").size
    assert_equal completed_count, fork_button_count
  end
end
