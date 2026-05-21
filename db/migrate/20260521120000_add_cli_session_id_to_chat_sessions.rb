class AddCliSessionIdToChatSessions < ActiveRecord::Migration[8.1]
  def change
    add_column :chat_sessions, :cli_session_id, :string
  end
end
