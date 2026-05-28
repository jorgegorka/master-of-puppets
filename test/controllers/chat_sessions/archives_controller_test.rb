require "test_helper"

class ChatSessions::ArchivesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as users(:one)
    @chat = chat_sessions(:one)
  end

  test "create archives the chat and redirects to the index" do
    assert_not @chat.archived?

    post chat_session_archive_path(@chat)

    assert_redirected_to chat_sessions_path
    assert @chat.reload.archived?
    assert_equal users(:one), @chat.archived_by
  end

  test "create is idempotent when the chat is already archived" do
    @chat.archive

    assert_no_difference -> { ChatSession::Archive.count } do
      post chat_session_archive_path(@chat)
    end

    assert_redirected_to chat_sessions_path
    assert @chat.reload.archived?
  end

  test "destroy unarchives the chat and redirects to the chat" do
    @chat.archive
    assert @chat.reload.archived?

    delete chat_session_archive_path(@chat)

    assert_redirected_to chat_session_path(@chat)
    assert_not @chat.reload.archived?
  end

  test "archiving is scoped to the current user (foreign chat is 404)" do
    foreign = users(:member).chat_sessions.create!(
      title:    "Their chat",
      model:    "claude-opus-4-7",
      provider: "anthropic"
    )

    post chat_session_archive_path(foreign)

    assert_response :not_found
    assert_not foreign.reload.archived?
  end
end
